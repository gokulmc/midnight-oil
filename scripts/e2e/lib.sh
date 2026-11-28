# shellcheck shell=bash
# Helpers for scripts/e2e.sh. Sourced, never run. Bash 3.2 compatible (macOS /bin/bash).
#
# Expects the caller to have set: E2E_DIR, ROOT (state dir), RUN (this run's logs), QHOST, SUITE, PREFIX.

# ---------------------------------------------------------------- logging, time

t_now() { date +%s; }
stamp() { date +%H:%M:%S; }
log() { printf '[%s] %s\n' "$(stamp)" "$*" >&2; [ -n "${RUN:-}" ] && printf '[%s] %s\n' "$(stamp)" "$*" >> "$RUN/e2e.log"; return 0; }
fmt_secs() { printf '%dm%02ds' $(($1 / 60)) $(($1 % 60)); }

# ---------------------------------------------------------------- results table

R_CASE=(); R_NAME=(); R_RES=(); R_NOTE=()
C_NAME=(); C_SECS=(); C_RES=()
CUR_CASE=""; CASE_T0=0; CASE_FAILS=0; CASE_CHECKS=0

case_begin() { CUR_CASE=$1; CASE_T0=$(t_now); CASE_FAILS=0; CASE_CHECKS=0; log "=== $1"; }
case_end() {
  local res=PASS
  [ "$CASE_FAILS" -gt 0 ] && res=FAIL
  [ "$CASE_CHECKS" -eq 0 ] && res=FAIL
  C_NAME+=("$CUR_CASE"); C_SECS+=($(( $(t_now) - CASE_T0 ))); C_RES+=("$res")
  log "=== $CUR_CASE: $res ($(fmt_secs $(( $(t_now) - CASE_T0 ))))"
}
record() { # PASS|FAIL name [note]
  R_CASE+=("$CUR_CASE"); R_NAME+=("$2"); R_RES+=("$1"); R_NOTE+=("${3-}")
  CASE_CHECKS=$((CASE_CHECKS + 1))
  if [ "$1" = FAIL ]; then CASE_FAILS=$((CASE_FAILS + 1)); log "  FAIL  $2 ${3:+-- $3}"; else log "  pass  $2"; fi
}
pass() { record PASS "$1"; }
fail() { record FAIL "$1" "${2-}"; }
trunc() { printf '%s' "$1" | tr '\n' ' ' | cut -c1-300; }

# check "name" cmd args...   (passes when the command exits 0)
check() { local n=$1 out; shift; if out=$("$@" 2>&1); then pass "$n"; else fail "$n" "$(trunc "$out")"; fi; }
eq() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "expected [$2] got [$(trunc "$3")]"; fi; }
ne() { if [ "$2" != "$3" ]; then pass "$1"; else fail "$1" "expected anything but [$2]"; fi; }
contains() { case "$2" in *"$3"*) pass "$1";; *) fail "$1" "[$3] not in [$(trunc "$2")]";; esac; }
lacks() { case "$2" in *"$3"*) fail "$1" "[$3] found in [$(trunc "$2")]";; *) pass "$1";; esac; }

# ---------------------------------------------------------------- JSON (python3)

# jget FILE 'python expression over d' -> prints the value (lists/dicts as JSON, bools as true/false)
jget() {
  python3 - "$1" "$2" <<'PY'
import json, sys
try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
    v = eval(sys.argv[2])
except Exception as e:  # noqa: BLE001
    print("JSONERR:%s" % e)
    sys.exit(1)
print(json.dumps(v) if isinstance(v, (list, dict)) else ("true" if v is True else "false" if v is False else "null" if v is None else v))
PY
}
# jstr 'json text' 'expr'
jstr() { local f; f=$(mktemp "$RUN/j.XXXXXX"); printf '%s' "$1" > "$f"; jget "$f" "$2"; local rc=$?; rm -f "$f"; return $rc; }

# ---------------------------------------------------------------- QPC over ssh

shell_join() { local o="" a; for a in "$@"; do o+=" $(printf '%q' "$a")"; done; printf '%s' "${o# }"; }

# qx cmd args...        run a command on QPC; every argument is quoted for the remote shell
qx() { ssh -n "${SSH_OPTS[@]}" "$QHOST" "$(shell_join "$@")"; }
# qpy sub args...       run scripts/e2e/qpc_tools.py there (streamed over stdin, never installed)
qpy() { ssh "${SSH_OPTS[@]}" "$QHOST" "$(shell_join env "MO_E2E_MAC_PREFIX=$PREFIX" python3 - "$@")" < "$E2E_DIR/qpc_tools.py"; }
# mo_remote 'json'      call the installed helper the way the app does
mo_remote() { printf '%s' "$1" | ssh "${SSH_OPTS[@]}" "$QHOST" 'python3 ~/mo/bin/mo-remote'; }
qpc_reachable() { ssh -n -o BatchMode=yes -o ConnectTimeout=8 "${SSH_OPTS[@]}" "$QHOST" true >/dev/null 2>&1; }

# ---------------------------------------------------------------- Mac helpers

encode_path() { printf '%s' "$1" | sed 's/[^A-Za-z0-9]/-/g'; }
mgit() { local d=$1; shift; env GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git -C "$d" "$@"; }
pid_alive() { [ -n "${1-}" ] && kill -0 "$1" 2>/dev/null; }
cmd_of() { ps -o command= -p "$1" 2>/dev/null || true; }

# desc_has PID REGEX -> exit 0 when some descendant of PID has a command line matching REGEX
desc_has() {
  ps -axo pid=,ppid=,command= | python3 -c '
import re, sys
root, rx = int(sys.argv[1]), re.compile(sys.argv[2])
kids, cmd = {}, {}
for line in sys.stdin:
    p = line.split(None, 2)
    if len(p) < 3:
        continue
    pid, ppid = int(p[0]), int(p[1])
    kids.setdefault(ppid, []).append(pid)
    cmd[pid] = p[2].strip()
stack, seen = [root], set()
while stack:
    x = stack.pop()
    for k in kids.get(x, []):
        if k not in seen:
            seen.add(k)
            stack.append(k)
            if rx.search(cmd.get(k, "")):
                sys.exit(0)
sys.exit(1)' "$1" "$2"
}
descendants() { local p; for p in $(pgrep -P "$1" 2>/dev/null); do descendants "$p"; echo "$p"; done; }

# ---------------------------------------------------------------- sessions (ptyclaude)

# sess_start NAME DIR [PROMPT]   start a real claude (and, with a prompt, run one turn to idle)
sess_start() {
  local name=$1 dir=$2 prompt=${3-}
  python3 "$E2E_DIR/ptyclaude.py" start --name "$name" --cwd "$dir" --state-dir "$SESS" \
    > "$SESS/$name.start.json" 2> "$SESS/$name.start.err" || return 1
  if [ -n "$prompt" ]; then
    python3 "$E2E_DIR/ptyclaude.py" send --name "$name" --state-dir "$SESS" --prompt "$prompt" --wait-idle 150 \
      >> "$SESS/$name.start.json" 2>> "$SESS/$name.start.err" || return 1
  fi
}
sess_pid() { cat "$SESS/$1.pid" 2>/dev/null; }
sess_sid() { cat "$SESS/$1.sid" 2>/dev/null; }
sess_send() { python3 "$E2E_DIR/ptyclaude.py" send --name "$1" --state-dir "$SESS" --prompt "$2" ${3:+--wait-idle "$3"}; }
sess_wait() { python3 "$E2E_DIR/ptyclaude.py" wait --name "$1" --state-dir "$SESS" --status "$2" --timeout "${3:-120}"; }
sess_status() { python3 "$E2E_DIR/ptyclaude.py" status --name "$1" --state-dir "$SESS" | python3 -c 'import json,sys;print(json.load(sys.stdin).get("status",""))'; }
# wait_sleeping NAME SECS: until the session has a running `sleep SECS` child (the Bash tool started it)
wait_sleeping() {
  local pid i; pid=$(sess_pid "$1")
  for i in $(seq 1 240); do
    desc_has "$pid" "(^| |/)sleep $2\$" && return 0
    pid_alive "$pid" || return 1
    sleep 0.5
  done
  return 1
}
turns_used() { # prompts typed into local sessions + extra turns (QPC tmux, claude -p)
  local n=0 f c
  for f in "$SESS"/*.cmd; do [ -f "$f" ] || continue; c=$(wc -l < "$f"); n=$((n + c)); done
  [ -f "$ROOT/extra-turns" ] && n=$((n + $(wc -l < "$ROOT/extra-turns")))
  echo "$n"
}
count_extra_turn() { echo "$1" >> "$ROOT/extra-turns"; }

# ---------------------------------------------------------------- the headless engine

# engine LABEL MODE [extra args]   foreground, with a watchdog. Sets E_RC E_OUT E_ERR.
engine_start() { # LABEL MODE [extra...] -> background; sets E_PID E_OUT E_ERR E_T0
  local label=$1 mode=$2; shift 2
  E_OUT="$RUN/$label.json"; E_ERR="$RUN/$label.err"; E_T0=$(t_now)
  local args=(--handoff-test "$mode" --cwd-prefix "$PREFIX" --prefs-suite "$SUITE" --host "${E_HOST:-$QHOST}" "$@")
  "$APP" "${args[@]}" > "$E_OUT" 2> "$E_ERR" &
  E_PID=$!
  echo "$E_PID engine" >> "$ROOT/procs"
  log "engine[$label] $mode $* (pid $E_PID)"
}
engine_wait() { # [limit secs] -> sets E_RC E_SECS and records slugs/session ids for cleanup
  local limit=${1:-420} t0=$E_T0
  while kill -0 "$E_PID" 2>/dev/null; do
    if [ $(( $(t_now) - t0 )) -gt "$limit" ]; then kill -9 "$E_PID" 2>/dev/null; log "engine watchdog killed pid $E_PID"; fi
    sleep 0.3
  done
  E_RC=0; { wait "$E_PID"; } 2>/dev/null || E_RC=$?
  E_SECS=$(( $(t_now) - t0 ))
  harvest_ids "$E_OUT"
  log "engine exit $E_RC after ${E_SECS}s"
}
engine() { engine_start "$@"; engine_wait; }
harvest_ids() { # slugs and session ids the engine reported, for cleanup
  [ -s "$1" ] || return 0
  python3 - "$1" "$ROOT" <<'PY' || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
slugs = [m.get("slug") for m in d.get("moved", []) if m.get("slug")]
sids = [m.get("sessionId") for m in d.get("moved", [])] + [m.get("forkId") for m in d.get("moved", [])] \
     + [r.get("sessionId") for r in d.get("restored", [])] + [r.get("forkId") for r in d.get("restored", [])]
with open(sys.argv[2] + "/slugs", "a") as f:
    f.write("".join(s + "\n" for s in slugs if s))
with open(sys.argv[2] + "/sids", "a") as f:
    f.write("".join(s + "\n" for s in sids if s))
PY
}
csv_of() { [ -f "$1" ] && sort -u "$1" | tr '\n' ',' | sed 's/,$//'; true; }

# moved_of REPO FIELD (from $E_OUT), restored_of REPO FIELD
moved_of() { jget "$E_OUT" "[m for m in d['moved'] if m['repo']=='$1'][0]['$2']"; }
restored_of() { jget "$E_OUT" "[m for m in d['restored'] if m['repo']=='$1'][0]['$2']"; }
skipped_reason() { jget "$E_OUT" "' | '.join(s['reason'] for s in d['skipped'] if s['cwd'].startswith('$1'))"; }

# prefs records (the suite the engine writes): prints "sid pending|confirmed" lines
prefs_records() {
  defaults export "$SUITE" - 2>/dev/null | python3 -c '
import json, plistlib, sys
raw = sys.stdin.buffer.read()
if not raw:
    sys.exit(0)
d = plistlib.loads(raw)
recs = json.loads(d.get("qpcSessions", b"{}") or b"{}")
for sid, r in sorted(recs.items()):
    print(sid, "pending" if r.get("pending") else "confirmed")'
}
