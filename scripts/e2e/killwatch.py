#!/usr/bin/env python3
"""SIGKILL a headless handoff process just after its `adopt` ssh starts (simulates the Mac dying).

  killwatch.py --pid ENGINE_PID --suite com.gokulmc.midnightoil.e2e [--delay 0.05] [--timeout 180]

The engine writes the pending record to its prefs before it sends `adopt` (the point of that record), and
the adopt ssh is the first `mo-remote` helper ssh it starts after that. So: wait for a pending record in the
suite, then for a child of ENGINE_PID running ssh ... mo-remote, sleep `delay`, SIGKILL the engine.
Only ever signals ENGINE_PID, which the caller started. The orphaned ssh child carries on and delivers adopt
to QPC, which is exactly the situation being tested. Prints JSON: how long after the ssh appeared it died.
"""
import argparse
import json
import os
import plistlib
import signal
import subprocess
import sys
import time


def pending(suite):
    p = subprocess.run(["defaults", "export", suite, "-"], capture_output=True)
    if p.returncode != 0 or not p.stdout:
        return []
    try:
        d = plistlib.loads(p.stdout)
        recs = json.loads(d.get("qpcSessions", b"{}") or b"{}")
    except Exception:  # noqa: BLE001
        return []
    return [sid for sid, r in recs.items() if r.get("pending")]


def adopt_ssh(engine):
    p = subprocess.run(["ps", "-axo", "pid=,ppid=,command="], capture_output=True, text=True)
    for line in p.stdout.splitlines():
        parts = line.split(None, 2)
        if len(parts) == 3 and parts[1] == str(engine) and "ssh" in parts[2] and "mo-remote" in parts[2]:
            return int(parts[0])
    return None


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--pid", type=int, required=True)
    ap.add_argument("--suite", required=True)
    ap.add_argument("--delay", type=float, default=0.05)
    ap.add_argument("--timeout", type=float, default=180)
    a = ap.parse_args()
    end = time.time() + a.timeout
    sids = []
    while time.time() < end and alive(a.pid):
        sids = pending(a.suite)
        if sids:
            break
        time.sleep(0.02)
    if not sids:
        print(json.dumps({"killed": False, "why": "no pending record appeared (engine gone or too slow)"}))
        return 1
    t_pending = time.time()
    while time.time() < end and alive(a.pid):
        ssh = adopt_ssh(a.pid)
        if ssh:
            t_ssh = time.time()
            time.sleep(a.delay)
            os.kill(a.pid, signal.SIGKILL)
            print(json.dumps({"killed": True, "pendingSessions": sids, "adoptSshPid": ssh,
                              "msAfterSshSeen": round((time.time() - t_ssh) * 1000),
                              "msPendingToSsh": round((t_ssh - t_pending) * 1000)}))
            return 0
        time.sleep(0.005)
    print(json.dumps({"killed": False, "why": "adopt ssh never appeared"}))
    return 1


if __name__ == "__main__":
    sys.exit(main())
