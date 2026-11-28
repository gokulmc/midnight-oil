#!/usr/bin/env python3
"""Stdlib-only tests for mo-remote's validation and filter logic.
Run on the Mac: python3 scripts/qpc/test_mo_remote.py
The tmux-dependent test skips itself when tmux isn't installed (it isn't on the Mac).
"""
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "mo-remote")

_tmp_root = tempfile.mkdtemp(prefix="mo-remote-test.")
os.environ["MO_ROOT"] = os.path.join(_tmp_root, "mo")
os.environ["MO_PROJECTS"] = os.path.join(_tmp_root, "projects")
os.environ["MO_CLAUDE"] = os.path.join(_tmp_root, "no-such-claude")
_loader = importlib.machinery.SourceFileLoader("mo_remote", SCRIPT)
_spec = importlib.util.spec_from_loader("mo_remote", _loader)
mo = importlib.util.module_from_spec(_spec)
_loader.exec_module(mo)


def sh(*argv, cwd=None):
    return subprocess.run(argv, cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


def put(path, text):
    with open(path, "w") as f:
        f.write(text)


def get(path):
    with open(path) as f:
        return f.read()


def make_repo(path):
    os.makedirs(path)
    sh("git", "init", "-q", "-b", "main", path)
    sh("git", "-C", path, "config", "user.email", "t@t")
    sh("git", "-C", path, "config", "user.name", "t")
    with open(os.path.join(path, "a.txt"), "w") as f:
        f.write("one\n")
    sh("git", "-C", path, "add", "-A")
    sh("git", "-C", path, "commit", "-qm", "init")


def cli(req, env=None):
    p = subprocess.run([sys.executable, SCRIPT], input=json.dumps(req), capture_output=True,
                       text=True, env=dict(os.environ, **(env or {})))
    return p.returncode, json.loads(p.stdout)


class Validation(unittest.TestCase):
    def test_rel(self):
        for good in ["a", "a/b", "Library/CloudStorage/GoogleDrive-x@y.com/My Drive/Code/x"]:
            self.assertTrue(mo.valid_rel(good), good)
        for bad in ["", "/abs", "a/../b", "..", "a//b", "./a", "-rf", "a\0b", 5, None]:
            self.assertFalse(mo.valid_rel(bad), repr(bad))
        self.assertTrue(mo.valid_rel("", allow_empty=True))

    def test_slug_sha_sid_branch(self):
        self.assertTrue(mo.SLUG_RE.match("midnight-oil-ab12"))
        for bad in ["", "Upper", "a b", "a;b", "x" * 41, "a/b", "../x"]:
            self.assertFalse(mo.SLUG_RE.match(bad), bad)
        self.assertTrue(mo.HEX_RE.match("a" * 40))
        self.assertFalse(mo.HEX_RE.match("g" * 40))
        self.assertFalse(mo.HEX_RE.match("a" * 39))
        self.assertTrue(mo.SID_RE.match("f49a506c-767c-487d-8460-e350cd0d85ff"))
        self.assertFalse(mo.SID_RE.match("../../etc"))
        for good in ["main", "feature/x-1", "release/1.2"]:
            self.assertTrue(mo.BRANCH_RE.match(good), good)
        for bad in ["-x", "a b", "a;b", "$(x)", ""]:
            self.assertFalse(mo.BRANCH_RE.match(bad), bad)

    def test_encode_path(self):
        p = "/Users/gokulmc/Library/CloudStorage/GoogleDrive-mcgokul123@gmail.com/My Drive/Code/x"
        self.assertEqual(mo.encode_path(p),
                         "-Users-gokulmc-Library-CloudStorage-GoogleDrive-mcgokul123-gmail-com-My-Drive-Code-x")
        self.assertEqual(mo.encode_path("/home/q/mo/a b/c"), "-home-q-mo-a-b-c")
        self.assertEqual(mo.encode_path("/x/\U0001F600"), "-x---")  # astral = two UTF-16 units

    def test_parse_github(self):
        for url in ["https://github.com/gokulmc/midnight-oil.git", "git@github.com:gokulmc/midnight-oil.git",
                    "https://github.com/gokulmc/midnight-oil", "ssh://git@github.com/gokulmc/midnight-oil.git"]:
            self.assertEqual(mo.parse_github(url), "gokulmc/midnight-oil", url)
        for url in ["https://gitlab.com/a/b.git", "https://github.com/a", "-oProxyCommand=x", None, "https://evil.com/github.com/a/b"]:
            self.assertIsNone(mo.parse_github(url), url)


class IgnoredFilter(unittest.TestCase):
    def test_filter(self):
        root = tempfile.mkdtemp(dir=_tmp_root)
        def touch(rel, size=1):
            p = os.path.join(root, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "wb") as f:
                f.truncate(size)
        touch(".env")
        touch("config.local.json")
        touch("node_modules/x/index.js")
        touch("dist/out.js")
        touch("big.bin", 60 * 1024 * 1024)
        touch("small-dir/a", 1024)
        for i in range(3):                       # 3 x 100 MiB sparse = 300 MiB > 200 MiB
            touch("models/w%d.bin" % i, 100 * 1024 * 1024)
        touch("deep/build/x")
        entries = [".env", "config.local.json", "node_modules/", "dist/", "big.bin",
                   "small-dir/", "models/", "deep/build/", ".DS_Store", "gone.txt"]
        kept, skipped = mo.filter_ignored(root, entries)
        self.assertEqual([k["path"] for k in kept], [".env", "config.local.json", "small-dir/"])
        why = {s["path"]: s["reason"] for s in skipped}
        self.assertEqual(why, {"node_modules/": "denylist", "dist/": "denylist",
                               "big.bin": "file>50MiB", "models/": "dir>200MiB",
                               "deep/build/": "denylist", ".DS_Store": "denylist"})

    def test_list_ignored_uses_git(self):
        d = os.path.join(_tmp_root, "ign")
        make_repo(d)
        with open(os.path.join(d, ".gitignore"), "w") as f:
            f.write(".env\nnode_modules/\n*.local.json\n")
        sh("git", "-C", d, "add", ".gitignore")
        sh("git", "-C", d, "commit", "-qm", "ign")
        for n in (".env", "x.local.json"):
            put(os.path.join(d, n), "s")
        os.makedirs(os.path.join(d, "node_modules"))
        put(os.path.join(d, "node_modules", "m.js"), "x")
        kept, skipped = mo.list_ignored(d)
        self.assertEqual(sorted(k["path"] for k in kept), [".env", "x.local.json"])
        self.assertEqual([s["path"] for s in skipped], ["node_modules/"])


class GitRecipes(unittest.TestCase):
    def test_snapshot_apply_roundtrip(self):
        src, dst = os.path.join(_tmp_root, "src"), os.path.join(_tmp_root, "dst")
        make_repo(src)
        sh("git", "clone", "-q", src, dst)
        base = sh("git", "-C", src, "rev-parse", "HEAD")
        put(os.path.join(src, "a.txt"), "changed\n")      # modify
        put(os.path.join(src, "new.txt"), "new\n")        # untracked
        snap = mo.snapshot(src, "refs/mo/test")
        # HEAD and the real index must not have moved
        self.assertEqual(sh("git", "-C", src, "rev-parse", "HEAD"), base)
        self.assertIn("a.txt", sh("git", "-C", src, "diff", "--name-only"))
        sh("git", "-C", dst, "fetch", "-q", src, "refs/mo/test:refs/mo/test")
        self.assertEqual(mo.apply_snapshot(dst, "main", base, snap), "applied")
        self.assertEqual(get(os.path.join(dst, "a.txt")), "changed\n")
        self.assertEqual(get(os.path.join(dst, "new.txt")), "new\n")
        self.assertEqual(sh("git", "-C", dst, "rev-parse", "HEAD"), base)
        # a second session in the same repo finds it already applied
        self.assertEqual(mo.apply_snapshot(dst, "main", base, snap), "already-applied")
        # a different snapshot on a dirty worktree is refused
        put(os.path.join(dst, "stray.txt"), "x")
        with self.assertRaises(mo.MoError):
            mo.apply_snapshot(dst, "main", base, base)


class Staging(unittest.TestCase):
    def test_staged_ignored_files_dont_make_the_worktree_dirty_and_merge_after_apply(self):
        src, dst = os.path.join(_tmp_root, "ssrc"), os.path.join(_tmp_root, "sdst")
        make_repo(src)
        put(os.path.join(src, ".gitignore"), ".env\n")
        sh("git", "-C", src, "add", "-A")
        sh("git", "-C", src, "commit", "-qm", "ign")
        sh("git", "clone", "-q", src, dst)
        sh("git", "-C", src, "checkout", "-q", "-b", "x")
        base = sh("git", "-C", src, "rev-parse", "HEAD")
        snap = mo.snapshot(src, "refs/mo/s")
        sh("git", "-C", dst, "fetch", "-q", src, "refs/mo/s:refs/mo/s")
        stage = os.path.join(mo.STAGING_DIR, "sid-stage")
        os.makedirs(stage)
        put(os.path.join(stage, ".env"), "SECRET\n")
        os.makedirs(os.path.join(stage, "cache"))
        put(os.path.join(stage, "cache", "c.dat"), "c\n")
        mo.apply_snapshot(dst, "main", base, snap)        # not dirty: nothing was rsync'd into the repo
        self.assertEqual(mo.merge_staging("sid-stage", dst), "merged staged files")
        self.assertEqual(get(os.path.join(dst, ".env")), "SECRET\n")
        self.assertEqual(get(os.path.join(dst, "cache", "c.dat")), "c\n")
        self.assertFalse(os.path.exists(stage))
        self.assertEqual(mo.merge_staging("sid-stage", dst), "no staged files")


class Cli(unittest.TestCase):
    def test_ping_without_claude(self):
        code, out = cli({"cmd": "ping"})
        self.assertEqual(code, 0)
        self.assertTrue(out["ok"])
        self.assertEqual(out["version"], mo.VERSION)
        self.assertIs(out["claudeLoggedIn"], False)
        self.assertEqual(out["moRoot"], os.environ["MO_ROOT"])

    def test_ping_logged_in_parse(self):
        fake = os.path.join(_tmp_root, "fake-claude")
        with open(fake, "w") as f:
            f.write('#!/bin/sh\necho \'{"loggedIn": true}\'\n')
        os.chmod(fake, 0o755)
        code, out = cli({"cmd": "ping"}, env={"MO_CLAUDE": fake})
        self.assertIs(out["claudeLoggedIn"], True)

    def test_unknown_and_bad_input(self):
        self.assertEqual(cli({"cmd": "nope"})[0], 1)
        code, out = cli({"cmd": "adopt", "rel": "../x", "subdir": "", "branch": "main",
                         "base": "a" * 40, "snap": "a" * 40, "sessionId": "x" * 8,
                         "slug": "ok", "rcName": "r"})
        self.assertEqual(code, 1)
        self.assertIn("bad rel", out["error"])
        for patch, msg in [({"slug": "Bad Slug"}, "bad slug"), ({"base": "zz"}, "bad base"),
                           ({"sessionId": "../../x"}, "bad sessionId"), ({"branch": "-x"}, "bad branch")]:
            req = {"cmd": "adopt", "rel": "r", "subdir": "", "branch": "main", "base": "a" * 40,
                   "snap": "a" * 40, "sessionId": "x" * 8, "slug": "ok", "rcName": "r"}
            req.update(patch)
            code, out = cli(req)
            self.assertEqual((code, out["error"]), (1, msg))

    def test_bad_mac_fields_rejected(self):
        for patch, msg in [({"macToplevel": "relative/path"}, "bad Mac path"), ({"macCwd": "/a\0b"}, "bad Mac path"),
                           ({"macToplevel": 5}, "bad Mac path"), ({"name": "x" * 201}, "bad name"),
                           ({"name": ["list"]}, "bad name")]:
            req = {"cmd": "adopt", "rel": "r", "subdir": "", "branch": "main", "base": "a" * 40,
                   "snap": "a" * 40, "sessionId": "x" * 8, "slug": "ok", "rcName": "r"}
            req.update(patch)
            code, out = cli(req)
            self.assertEqual((code, out["error"]), (1, msg), patch)

    def test_adopt_records_mac_fields_and_list_returns_them(self):
        rel = "mac-fields"
        make_repo(os.path.join(os.environ["MO_ROOT"], rel))
        sid = "99999999-aaaa-bbbb-cccc-000000000001"
        req = {"rel": rel, "subdir": "", "branch": "main", "base": "a" * 40, "snap": "b" * 40, "sessionId": sid,
               "slug": "mac-fields-9999", "rcName": "qpc · m", "macToplevel": "/Users/x/proj", "macCwd": "/Users/x/proj/sub",
               "name": "my session"}
        # No systemd-run / real adopt here: pretend the unit started and nothing is in tmux.
        saved_run, saved_alive = mo.run, mo.tmux_alive
        mo.run = lambda argv, **kw: subprocess.CompletedProcess(argv, 0, "", "")
        mo.tmux_alive = lambda slug: False
        try:
            self.assertEqual(mo.cmd_adopt(req), {"started": True})
            st = mo.load_state(sid)
            self.assertEqual((st["macToplevel"], st["macCwd"], st["name"], st["status"]),
                             ("/Users/x/proj", "/Users/x/proj/sub", "my session", "starting"))
            listed = {x["sessionId"]: x for x in mo.cmd_list({})["sessions"]}
            self.assertEqual(listed[sid]["macToplevel"], "/Users/x/proj")
            self.assertEqual(listed[sid]["rel"], rel)
            # An older Mac app sends no Mac fields: still accepted, stored as null.
            old = dict(req, sessionId="99999999-aaaa-bbbb-cccc-000000000002", slug="mac-fields-0002")
            for k in ("macToplevel", "macCwd", "name"):
                del old[k]
            mo.cmd_adopt(old)
            self.assertIsNone(mo.load_state(old["sessionId"])["macToplevel"])
        finally:
            mo.run, mo.tmux_alive = saved_run, saved_alive
            for n in ("0001", "0002"):
                mo.cmd_forget({"sessionId": "99999999-aaaa-bbbb-cccc-00000000" + n})

    def test_prepare_without_origin(self):
        rel = "mo-spike2/app with space"
        code, out = cli({"cmd": "prepare", "rel": rel, "branch": "main"})
        self.assertEqual((code, out["created"]), (0, True))
        d = os.path.join(os.environ["MO_ROOT"], rel)
        self.assertEqual(sh("git", "-C", d, "config", "user.name"), "mo")
        self.assertEqual(sh("git", "-C", d, "config", "user.email"), "mo@midnight-oil")
        code, out = cli({"cmd": "prepare", "rel": rel})
        self.assertEqual(out["created"], False)

    @unittest.skipUnless(shutil.which("tmux"), "tmux not installed here")
    def test_adopt_and_retire_with_fake_claude(self):
        rel = "tmux-case"
        d = os.path.join(os.environ["MO_ROOT"], rel)
        make_repo(d)
        base = sh("git", "-C", d, "rev-parse", "HEAD")
        sid = "11111111-2222-3333-4444-555555555555"
        enc = os.path.join(os.environ["MO_PROJECTS"], mo.encode_path(d))
        fake = os.path.join(_tmp_root, "fake-claude-run")
        with open(fake, "w") as f:
            f.write('#!/bin/sh\nmkdir -p "%s"; echo "{}" > "%s/forked-0000.jsonl"\n'
                    'while read l; do [ "$l" = /exit ] && exit 0; done\n' % (enc, enc))
        os.chmod(fake, 0o755)
        st = {"sessionId": sid, "slug": "tmux-case", "rel": rel, "subdir": "", "branch": "main",
              "base": base, "snap": base, "rcName": "qpc · t", "status": "starting", "error": None,
              "forkId": None, "cwd": d, "encodedDir": enc}
        mo.save_state(st)
        saved = mo.CLAUDE
        mo.CLAUDE = fake
        try:
            mo.adopt_run(mo.state_path(sid))
            self.assertEqual(mo.load_state(sid)["status"], "running")
            self.assertEqual(mo.load_state(sid)["forkId"], "forked-0000")
            self.assertTrue(mo.tmux_alive("tmux-case"))
            out = mo.cmd_retire({"sessionId": sid})
            self.assertEqual(out["forkId"], "forked-0000")
            self.assertFalse(mo.tmux_alive("tmux-case"))
        finally:
            mo.CLAUDE = saved


def tearDownModule():
    shutil.rmtree(_tmp_root, ignore_errors=True)


if __name__ == "__main__":
    unittest.main(verbosity=2)
