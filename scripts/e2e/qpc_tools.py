#!/usr/bin/env python3
"""QPC-side helpers for scripts/e2e.sh. Streamed over ssh (`ssh $E2E_HOST python3 - <cmd> ...`), never installed.

  status SESSION_ID               the ~/.claude/sessions file of the Claude with that session id (JSON, {} if none)
  tmux                            JSON list of {name, path} for every tmux session
  turn SESSION_ID SLUG PROMPT [SECS]
                                  type PROMPT into tmux session mo-SLUG, approve permission prompts, and return
                                  when that Claude is idle again (JSON {"ok", "secs", "approved"})
  cleanup [--slugs a,b] [--sids x,y]
  verify  [--slugs a,b] [--sids x,y]

Everything it touches belongs to the e2e run: repos under ~/mo/mo-e2e, state files whose rel starts with
mo-e2e/, tmux sessions named for those states (or sitting in ~/mo/mo-e2e), and the slugs / session ids the
caller names. Nothing else.
"""
import fcntl
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

HOME = os.path.expanduser("~")
MO = os.path.join(HOME, "mo")
E2E = os.path.join(MO, "mo-e2e")
# The Mac-side prefix the e2e uses (<Mac home>/mo-e2e), passed in by lib.sh's qpy().
MAC_PREFIX = os.environ.get("MO_E2E_MAC_PREFIX", "")
CLAUDE = os.path.join(HOME, ".claude")
CLAUDE_JSON = os.path.join(HOME, ".claude.json")


def sh(*argv):
    return subprocess.run(argv, capture_output=True, text=True)


def tmux_list():
    p = sh("tmux", "list-sessions", "-F", "#{session_name}\t#{pane_current_path}")
    out = []
    for line in p.stdout.splitlines() if p.returncode == 0 else []:
        n, _, path = line.partition("\t")
        out.append({"name": n, "path": path})
    return out


def states():
    out = []
    for f in glob.glob(os.path.join(MO, "state", "*.json")):
        try:
            with open(f) as fh:
                st = json.load(fh)
        except (OSError, ValueError):
            continue
        if str(st.get("rel", "")).startswith("mo-e2e/") or (MAC_PREFIX and str(st.get("macToplevel", "")).startswith(MAC_PREFIX)):
            out.append((f, st))
    return out


def procs_in_e2e():
    out = []
    for d in glob.glob("/proc/[0-9]*"):
        try:
            cwd = os.readlink(d + "/cwd")
        except OSError:
            continue
        if cwd == E2E or cwd.startswith(E2E + "/"):
            out.append(int(os.path.basename(d)))
    return out


def claude_json_keys():
    try:
        with open(CLAUDE_JSON) as f:
            return [k for k in json.load(f).get("projects", {}) if k == E2E or k.startswith(E2E + "/")]
    except (OSError, ValueError):
        return []


def drop_claude_json_projects():
    keys = claude_json_keys()
    if not keys:
        return 0
    os.makedirs(os.path.join(MO, "state"), exist_ok=True)
    with open(os.path.join(MO, "state", "lock-claude-json"), "w") as lk:
        fcntl.flock(lk, fcntl.LOCK_EX)
        with open(CLAUDE_JSON) as f:
            data = json.load(f)
        for k in [k for k in data.get("projects", {}) if k == E2E or k.startswith(E2E + "/")]:
            del data["projects"][k]
        mode = os.stat(CLAUDE_JSON).st_mode & 0o777
        fd, tmp = tempfile.mkstemp(prefix=".claude.json.e2e.", dir=HOME)
        with os.fdopen(fd, "w") as f:
            json.dump(data, f, indent=2)
        os.chmod(tmp, mode)
        os.replace(tmp, CLAUDE_JSON)
    return len(keys)


def collect(args):
    slugs, sids = set(), set()
    for i, a in enumerate(args):
        if a == "--slugs" and i + 1 < len(args):
            slugs |= {x for x in args[i + 1].split(",") if x}
        if a == "--sids" and i + 1 < len(args):
            sids |= {x for x in args[i + 1].split(",") if x}
    return slugs, sids


def leftovers(slugs, sids):
    st = states()
    names = {"mo-" + s["slug"] for _, s in st} | {"mo-" + s for s in slugs}
    return {
        "tmux": [t["name"] for t in tmux_list() if t["name"] in names or t["path"] == E2E or t["path"].startswith(E2E + "/")],
        "state": [os.path.basename(f) for f, _ in st],
        "locks": [os.path.basename(f) for f in glob.glob(os.path.join(MO, "state", "lock-mo-e2e*"))],
        "staging": [d for d in (os.path.join(MO, "staging", s) for s in sids | {x["sessionId"] for _, x in st})
                    if os.path.exists(d)],
        "logs": [os.path.basename(f) for f in glob.glob(os.path.join(MO, "log", "*.log"))
                 if os.path.basename(f)[:-4] in slugs | {x["slug"] for _, x in st}],
        "repos": [E2E] if os.path.exists(E2E) else [],
        "transcripts": glob.glob(os.path.join(CLAUDE, "projects", "*mo-e2e*")),
        "claudeJsonProjects": claude_json_keys(),
        "sessionFiles": [os.path.basename(f) for f in glob.glob(os.path.join(CLAUDE, "sessions", "*.json"))
                         if str(read(f).get("cwd", "")).startswith(E2E)],
        "processes": procs_in_e2e(),
    }


def read(f):
    try:
        with open(f) as fh:
            return json.load(fh)
    except (OSError, ValueError):
        return {}


def cleanup(args):
    slugs, sids = collect(args)
    st = states()
    for _, s in st:
        slugs.add(s["slug"])
        sids.add(s["sessionId"])
        if s.get("forkId"):
            sids.add(s["forkId"])
    # 1. tmux (and the claude inside) first, so nothing writes while we delete.
    for t in tmux_list():
        if t["name"] in {"mo-" + s for s in slugs} or t["path"] == E2E or t["path"].startswith(E2E + "/"):
            sh("tmux", "kill-session", "-t", "=" + t["name"])
    for pid in procs_in_e2e():
        try:
            os.kill(pid, 15)
        except OSError:
            pass
    # 2. the helper's per-session files
    for f, s in st:
        try:
            os.unlink(f)
        except OSError:
            pass
    for sid in sids:
        shutil.rmtree(os.path.join(MO, "staging", sid), ignore_errors=True)
    for slug in slugs:
        try:
            os.unlink(os.path.join(MO, "log", slug + ".log"))
        except OSError:
            pass
    for f in glob.glob(os.path.join(MO, "state", "lock-mo-e2e*")):
        try:
            os.unlink(f)
        except OSError:
            pass
    # 3. repos, transcripts, claude's own bookkeeping
    shutil.rmtree(E2E, ignore_errors=True)
    for d in glob.glob(os.path.join(CLAUDE, "projects", "*mo-e2e*")):
        shutil.rmtree(d, ignore_errors=True)
    for f in glob.glob(os.path.join(CLAUDE, "sessions", "*.json")):
        if str(read(f).get("cwd", "")).startswith(E2E):
            base = f[:-5]
            for g in [f] + glob.glob(base + ".*.key"):
                try:
                    os.unlink(g)
                except OSError:
                    pass
    for sid in sids:
        if re.match(r"^[0-9a-f-]{36}$", sid):
            for base in ("session-env", "file-history"):
                shutil.rmtree(os.path.join(CLAUDE, base, sid), ignore_errors=True)
    dropped = drop_claude_json_projects()
    return {"droppedClaudeJsonProjects": dropped, "slugs": sorted(slugs), "sids": sorted(sids)}


def session_file(sid):
    for f in glob.glob(os.path.join(CLAUDE, "sessions", "*.json")):
        d = read(f)
        if d.get("sessionId") == sid:
            return f
    return None


def turn(sid, slug, prompt, secs):
    target = "=mo-%s:" % slug
    t_end = time.time() + secs
    f = None
    while time.time() < t_end:           # the session file appears a moment after claude starts
        f = session_file(sid)
        if f and read(f).get("status") == "idle":
            break
        time.sleep(0.5)
    else:
        return {"ok": False, "why": "claude %s never became idle (status %s)" % (sid, read(f).get("status") if f else "no session file")}
    t0 = int(time.time() * 1000)
    sh("tmux", "send-keys", "-t", target, "-l", prompt)
    time.sleep(0.6)
    sh("tmux", "send-keys", "-t", target, "Enter")
    start, approved, last_perm, stable = time.time(), 0, 0.0, 0
    while time.time() < t_end:
        d = read(f)
        if d.get("status") == "waiting" and "permission" in str(d.get("waitingFor", "")) and time.time() - last_perm > 2.5:
            sh("tmux", "send-keys", "-t", target, "Enter")   # option 1 is "Yes"
            approved += 1
            last_perm = time.time()
        if d.get("status") == "idle" and d.get("statusUpdatedAt", 0) > t0:
            stable += 1
            if stable >= 2:
                return {"ok": True, "secs": round(time.time() - start, 1), "approved": approved}
        else:
            stable = 0
        time.sleep(1.0 if stable else 0.5)
    return {"ok": False, "why": "not idle after %ds (status %s)" % (secs, read(f).get("status")), "approved": approved}


def main():
    cmd, args = sys.argv[1], sys.argv[2:]
    if cmd == "status":
        for f in glob.glob(os.path.join(CLAUDE, "sessions", "*.json")):
            d = read(f)
            if d.get("sessionId") == args[0]:
                d["alive"] = os.path.exists("/proc/%s" % d.get("pid"))
                print(json.dumps(d))
                return
        print("{}")
    elif cmd == "turn":
        print(json.dumps(turn(args[0], args[1], args[2], int(args[3]) if len(args) > 3 else 180)))
    elif cmd == "tmux":
        print(json.dumps(tmux_list()))
    elif cmd == "cleanup":
        print(json.dumps(cleanup(args)))
    elif cmd == "verify":
        slugs, sids = collect(args)
        print(json.dumps(leftovers(slugs, sids)))
    else:
        sys.exit("unknown command")


if __name__ == "__main__":
    main()
