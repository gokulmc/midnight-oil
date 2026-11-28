#!/usr/bin/env python3
"""Drive a real interactive `claude` in a pty, for scripts/e2e.sh.

  ptyclaude.py start  --name N --cwd DIR --state-dir S      start a session in the background
  ptyclaude.py send   --name N --state-dir S --prompt TEXT [--wait-idle SECS]
  ptyclaude.py wait   --name N --state-dir S --status shell|idle|... [--timeout SECS]
  ptyclaude.py status --name N --state-dir S                 print the session file (JSON)
  ptyclaude.py stop   --name N --state-dir S                 SIGTERM the driver it started

`start` forks a daemon that owns the pty, runs claude in DIR with CLAUDE*/ANTHROPIC_*/AI_AGENT scrubbed
from the environment (so it behaves like a session the user opened in Terminal, not one nested in another
Claude), answers the folder-trust and new-MCP-server prompts, approves permission prompts, and returns once
~/.claude/sessions/<pid>.json exists. The daemon keeps running (so the session stays alive) until claude
exits or `stop`. Files in S: N.pid (claude), N.driver.pid, N.sid, N.log, N.raw, N.cmd/N.ack (control).
Everything it signals is a pid it started itself.
"""
import argparse
import fcntl
import glob
import json
import os
import pty
import re
import select
import shutil
import signal
import struct
import sys
import termios
import time

SESSIONS = os.path.expanduser("~/.claude/sessions")


def scrubbed_env():
    env = {k: v for k, v in os.environ.items()
           if not (k.startswith("CLAUDE") or k == "AI_AGENT" or k.startswith("ANTHROPIC_"))}
    env["TERM"] = "xterm-256color"
    return env


def find_claude():
    p = shutil.which("claude", path=scrubbed_env().get("PATH"))
    if p:
        return p
    for c in sorted(glob.glob(os.path.expanduser("~/.nvm/versions/node/*/bin/claude")), reverse=True):
        return c
    for c in (os.path.expanduser("~/.local/bin/claude"), "/usr/local/bin/claude", "/opt/homebrew/bin/claude"):
        if os.access(c, os.X_OK):
            return c
    # The VS Code extension bundles its own binary in a versioned folder that moves on every
    # auto-update, so take the newest one rather than a path that goes stale.
    def ver(path):
        m = re.search(r"claude-code-([0-9.]+)", path)
        return tuple(int(x) for x in m.group(1).split(".") if x.isdigit()) if m else ()
    ext = glob.glob(os.path.expanduser("~/.vscode/extensions/anthropic.claude-code-*/resources/native-binary/claude"))
    for c in sorted(ext, key=ver, reverse=True):
        if os.access(c, os.X_OK):
            return c
    sys.exit("ptyclaude: can't find the claude binary")


def paths(a):
    b = os.path.join(a.state_dir, a.name)
    return {k: b + "." + k for k in ("pid", "driver.pid", "sid", "log", "raw", "cmd", "ack", "ready", "error", "exit")}


def read_session(pid):
    try:
        with open(os.path.join(SESSIONS, "%d.json" % pid)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def read_int(path):
    try:
        with open(path) as f:
            return int(f.read().strip())
    except (OSError, ValueError):
        return None


def strip_ansi(s):
    return re.sub(r"\x1b\[[0-9;?]*[ -/]*[@-~]|\x1b\][^\x07]*\x07", "", s)


# --------------------------------------------------------------------------- daemon

def daemon(a, P):
    log = open(P["log"], "a", buffering=1)
    raw = open(P["raw"], "ab", buffering=0)

    def L(msg):
        log.write("%.2f %s\n" % (time.time(), msg))

    claude = a.claude or find_claude()
    pid, fd = pty.fork()
    if pid == 0:
        os.chdir(a.cwd)
        env = scrubbed_env()
        os.execve(claude, [claude] + a.claude_arg, env)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 45, 140, 0, 0))
    L("claude pid %d in %s" % (pid, a.cwd))
    with open(P["pid"], "w") as f:
        f.write(str(pid))

    def on_term(*_):
        L("SIGTERM: stopping claude")
        try:
            os.kill(pid, signal.SIGTERM)
        except OSError:
            pass
        # Keep draining the pty while claude shuts down: a process exiting with unread tty output
        # can hang in the kernel (state "E") until the master side reads or closes.
        end = time.time() + 6
        reaped = False
        while time.time() < end:
            if os.waitpid(pid, os.WNOHANG) != (0, 0):
                reaped = True
                break
            r, _, _ = select.select([fd], [], [], 0.2)
            if r:
                try:
                    os.read(fd, 65536)
                except OSError:
                    pass
        if not reaped:
            try:
                os.kill(pid, signal.SIGKILL)
                os.close(fd)
                os.waitpid(pid, 0)
            except OSError:
                pass
        sys.exit(0)

    signal.signal(signal.SIGTERM, on_term)

    buf = ""
    ready = False
    mcp_enter_at, mcp_enters = 0.0, 0
    cmd_off = 0
    last_perm = 0.0
    started = time.time()
    exit_status = None
    while True:
        r, _, _ = select.select([fd], [], [], 0.25)
        if r:
            try:
                data = os.read(fd, 65536)
            except OSError:
                break
            if not data:
                break
            if os.fstat(raw.fileno()).st_size < 8 * 1024 * 1024:
                raw.write(data)
            buf = (buf + data.decode("utf-8", "replace"))[-6000:]
        sq = re.sub(r"\s+", "", strip_ansi(buf))

        if "Itrustthisfolder" in sq and "Entertoconfirm" in sq:
            sel = re.findall(r"❯\x1b\[4G([A-Za-z, ]+)", buf)
            L("trust prompt; selector is on %r" % (sel[-1:],))
            for attempt in range(0 if sel and sel[-1].startswith("Yes") else 4):
                chunk = b""
                os.write(fd, b"\x1b[B")
                end = time.time() + 1.5
                while time.time() < end:
                    rr, _, _ = select.select([fd], [], [], 0.2)
                    if rr:
                        c = os.read(fd, 65536)
                        raw.write(c)
                        chunk += c
                marks = re.findall(r"❯\x1b\[4G([A-Za-z, ]+)", chunk.decode("utf-8", "replace"))
                L("after Down #%d the selector is on %r" % (attempt + 1, marks[-1:]))
                if marks and marks[-1].startswith("Yes"):
                    break
            os.write(fd, b"\r")
            buf = ""
            time.sleep(2)
            continue
        if "NewMCPserverfound" in sq and "Entertoconfirm" in sq:
            L("MCP-server prompt: Enter (the default is to continue without it)")
            # The prompt can be drawn before the TUI reads input (seen at 0.4 s after launch with
            # claude 2.1.322): wait a moment first, and below resend if it's still not past it.
            time.sleep(1.0)
            os.write(fd, b"\r")
            mcp_enter_at = time.time()
            buf = ""
            time.sleep(2)
            continue

        sess = read_session(pid)
        if not ready and sess is None and mcp_enter_at and mcp_enters < 4 and time.time() - mcp_enter_at > 5:
            L("still no session file after the MCP prompt; Enter again")
            os.write(fd, b"\r")   # on an empty input box this is a no-op
            mcp_enters += 1
            mcp_enter_at = time.time()
        if not ready and sess is not None:
            time.sleep(1.5)  # let the TUI start reading input
            with open(P["sid"], "w") as f:
                f.write(sess["sessionId"])
            with open(P["ready"], "w") as f:
                f.write("%d" % pid)
            ready = True
            L("ready: session %s" % sess["sessionId"])
        if not ready and time.time() - started > a.ready_timeout:
            with open(P["error"], "w") as f:
                f.write("no ~/.claude/sessions/%d.json after %ds" % (pid, a.ready_timeout))
            L("gave up waiting for the session file")
            try:
                os.kill(pid, signal.SIGTERM)
            except OSError:
                pass

        # Permission prompts: claude says it is waiting (preferred), or the screen shows the question.
        if ready and time.time() - last_perm > 2.5:
            waiting = bool(sess) and sess.get("status") == "waiting" and "permission" in str(sess.get("waitingFor", ""))
            on_screen = re.search(r"Doyouwantto(proceed|run|allow|create|make|edit|write)", sq)
            if waiting or on_screen:
                L("permission prompt (%s) -> Enter" % ("status" if waiting else "screen"))
                os.write(fd, b"\r")
                last_perm = time.time()
                buf = ""

        # Control commands from `send`.
        if ready and os.path.exists(P["cmd"]):
            with open(P["cmd"]) as f:
                f.seek(cmd_off)
                lines = f.readlines()
                cmd_off = f.tell()
            for line in lines:
                try:
                    c = json.loads(line)
                except ValueError:
                    continue
                L("typing prompt %s" % c.get("id"))
                os.write(fd, c["prompt"].encode())
                time.sleep(0.5)
                os.write(fd, b"\r")
                with open(P["ack"], "w") as f:
                    json.dump({"id": c.get("id"), "t": int(time.time() * 1000)}, f)
                buf = ""

        done = os.waitpid(pid, os.WNOHANG)
        if done != (0, 0):
            exit_status = done[1]
            break
    if exit_status is None:
        try:
            _, exit_status = os.waitpid(pid, 0)
        except OSError:
            exit_status = -1
    L("claude exited, wait status %s" % exit_status)
    with open(P["exit"], "w") as f:
        f.write(str(exit_status))


def cmd_start(a):
    os.makedirs(a.state_dir, exist_ok=True)
    P = paths(a)
    for k in P.values():
        try:
            os.unlink(k)
        except OSError:
            pass
    if not os.path.isdir(a.cwd):
        sys.exit("ptyclaude: no such directory %s" % a.cwd)
    child = os.fork()
    if child == 0:
        os.setsid()
        if os.fork() != 0:
            os._exit(0)
        devnull = os.open(os.devnull, os.O_RDWR)
        for n in (0, 1, 2):
            os.dup2(devnull, n)
        with open(P["driver.pid"], "w") as f:
            f.write(str(os.getpid()))
        try:
            daemon(a, P)
        except BaseException as e:  # noqa: BLE001
            with open(P["error"], "w") as f:
                f.write(repr(e))
        os._exit(0)
    os.waitpid(child, 0)
    end = time.time() + a.ready_timeout + 5
    while time.time() < end:
        if os.path.exists(P["ready"]):
            pid = read_int(P["pid"])
            print(json.dumps({"name": a.name, "pid": pid, "driverPid": read_int(P["driver.pid"]),
                              "sessionId": open(P["sid"]).read().strip()}))
            return 0
        if os.path.exists(P["error"]) or os.path.exists(P["exit"]):
            break
        time.sleep(0.2)
    err = open(P["error"]).read() if os.path.exists(P["error"]) else "claude exited or never wrote its session file"
    sys.stderr.write("ptyclaude start %s failed: %s (see %s)\n" % (a.name, err, P["log"]))
    return 1


# --------------------------------------------------------------------------- control

def session_for(a):
    pid = read_int(paths(a)["pid"])
    return pid, (read_session(pid) if pid else None)


def cmd_send(a):
    P = paths(a)
    pid, _ = session_for(a)
    if not pid or not alive(pid):
        sys.stderr.write("ptyclaude send %s: the session isn't running\n" % a.name)
        return 1
    ident = int(time.time() * 1000)
    with open(P["cmd"], "a") as f:
        f.write(json.dumps({"id": ident, "prompt": a.prompt}) + "\n")
    end = time.time() + 20
    ack = None
    while time.time() < end:
        try:
            with open(P["ack"]) as f:
                x = json.load(f)
            if x.get("id") == ident:
                ack = x["t"]
                break
        except (OSError, ValueError):
            pass
        time.sleep(0.1)
    if ack is None:
        sys.stderr.write("ptyclaude send %s: the driver never typed the prompt\n" % a.name)
        return 1
    if not a.wait_idle:
        return 0
    # Done = claude changed state after the prompt was typed AND is idle again (twice, 1 s apart).
    end = time.time() + a.wait_idle
    stable = 0
    while time.time() < end:
        if not alive(pid):
            sys.stderr.write("ptyclaude send %s: claude exited during the turn\n" % a.name)
            return 1
        s = read_session(pid) or {}
        if s.get("status") == "idle" and s.get("statusUpdatedAt", 0) > ack:
            stable += 1
            if stable >= 2:
                return 0
            time.sleep(1.0)
            continue
        stable = 0
        time.sleep(0.25)
    sys.stderr.write("ptyclaude send %s: not idle after %ds (status %s)\n" % (a.name, a.wait_idle, (read_session(pid) or {}).get("status")))
    return 1


def cmd_wait(a):
    pid, _ = session_for(a)
    end = time.time() + a.timeout
    while time.time() < end:
        if not pid or not alive(pid):
            sys.stderr.write("ptyclaude wait %s: the session isn't running\n" % a.name)
            return 1
        if (read_session(pid) or {}).get("status") == a.status:
            return 0
        time.sleep(0.2)
    sys.stderr.write("ptyclaude wait %s: status never became %s (now %s)\n" % (a.name, a.status, (read_session(pid) or {}).get("status")))
    return 1


def cmd_status(a):
    _, s = session_for(a)
    print(json.dumps(s or {}))
    return 0


def cmd_stop(a):
    P = paths(a)
    d = read_int(P["driver.pid"])
    if d and alive(d):
        try:
            with os.popen("ps -o command= -p %d" % d) as p:
                cmdline = p.read()
            if "ptyclaude" in cmdline:
                os.kill(d, signal.SIGTERM)
        except OSError:
            pass
    return 0


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("start", "send", "wait", "status", "stop"):
        p = sub.add_parser(name)
        p.add_argument("--name", required=True)
        p.add_argument("--state-dir", required=True)
        if name == "start":
            p.add_argument("--cwd", required=True)
            p.add_argument("--claude")
            p.add_argument("--claude-arg", action="append", default=[])
            p.add_argument("--ready-timeout", type=int, default=150)   # a loaded Mac starts claude slowly
        if name == "send":
            p.add_argument("--prompt", required=True)
            p.add_argument("--wait-idle", type=int, default=0)
        if name == "wait":
            p.add_argument("--status", required=True)
            p.add_argument("--timeout", type=int, default=120)
    a = ap.parse_args()
    return {"start": cmd_start, "send": cmd_send, "wait": cmd_wait, "status": cmd_status, "stop": cmd_stop}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
