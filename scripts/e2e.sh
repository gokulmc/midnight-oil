#!/usr/bin/env bash
# End-to-end regression test for Midnight Oil's Remote Compute, against a real always-on machine
# (reached with key-less ssh, e.g. Tailscale SSH) with real interactive `claude` sessions.
#
#   E2E_HOST=user@host E2E_REMOTE_HOME=/home/user scripts/e2e.sh [options]
#
# E2E_HOST is the remote machine, E2E_REMOTE_HOME its home directory (both required: this is the
# maintainer's real-hardware regression, there is no default machine). The Mac side lives in
# $HOME/mo-e2e. Self-checking (PASS/FAIL table, non-zero exit on any
# failure) and self-cleaning (a trap removes everything it made on both machines and proves it).
#
#   scripts/e2e.sh [--build] [--with-tailscale-down] [--keep-logs] [--allow-stale]
#
# See README.md ("Testing") for what it covers. Never uses the GUI and never touches the running app: the
# headless binary is pointed at its own prefs suite and at ~/mo-e2e only.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
E2E_DIR="$REPO/scripts/e2e"

# ---------------------------------------------------------------------------------- constants
readonly PREFIX="$HOME/mo-e2e"                   # the ONLY --cwd-prefix this script ever passes
readonly SUITE=com.gokulmc.midnightoil.e2e         # the ONLY prefs suite
readonly QHOST="${E2E_HOST:-}"
readonly QHOME="${E2E_REMOTE_HOME:-}"
readonly QMO=$QHOME/mo
readonly TAILSCALE=/Applications/Tailscale.app/Contents/MacOS/Tailscale
APP="$REPO/Midnight Oil.app/Contents/MacOS/MidnightOil"
ROOT="/tmp/mo-e2e-$(id -u)"
SESS="$ROOT/sessions"
RUN="$ROOT/run-$(date +%Y%m%d-%H%M%S)"

DO_BUILD=0; WITH_TS_DOWN=0; KEEP_LOGS=0; ALLOW_STALE=0
for a in "$@"; do
  case "$a" in
    --build) DO_BUILD=1;;
    --with-tailscale-down) WITH_TS_DOWN=1;;
    --keep-logs) KEEP_LOGS=1;;
    --allow-stale) ALLOW_STALE=1;;
    -h|--help) sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'; exit 0;;
    *) echo "unknown option: $a (try --help)" >&2; exit 2;;
  esac
done

# Behave like a session opened in Terminal, not one nested inside another Claude.
for v in $(compgen -e); do case "$v" in CLAUDE*|ANTHROPIC_*|AI_AGENT) unset "$v";; esac; done

[ -n "$HOME" ] && [ -d "$HOME" ] || { echo "e2e: HOME is not set to a directory" >&2; exit 2; }
if [ -z "$QHOST" ] || [ -z "$QHOME" ]; then
  echo "e2e: set E2E_HOST (user@host of the remote machine) and E2E_REMOTE_HOME (its home directory), e.g." >&2
  echo "     E2E_HOST=me@my-server E2E_REMOTE_HOME=/home/me scripts/e2e.sh --build" >&2
  exit 2
fi
[ "$(uname)" = Darwin ] || { echo "e2e: macOS only" >&2; exit 2; }

mkdir -p "$ROOT" "$SESS" "$RUN"; chmod 700 "$ROOT"
find "$ROOT" -maxdepth 1 -name 'run-*' -not -path "$RUN" -exec rm -rf {} + 2>/dev/null || true
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=5 -o ServerAliveCountMax=6
          -o ControlMaster=auto -o "ControlPath=$ROOT/mux-%C" -o ControlPersist=30 -o LogLevel=ERROR)
# shellcheck source=e2e/lib.sh
. "$E2E_DIR/lib.sh"

FINAL_N=0; FINAL_FAIL=0; ABORT_MSG=""; TS_CHANGED=0; CLEAN_NOTES=(); FINISHED=0; T_START=$(t_now)
PTY="$E2E_DIR/ptyclaude.py"

# ---------------------------------------------------------------------------------- lock
LOCK="$ROOT/lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  old=$(cat "$LOCK/pid" 2>/dev/null || true)
  if pid_alive "$old" && cmd_of "$old" | grep -q 'e2e.sh'; then
    echo "e2e: another run is in progress (pid $old)" >&2; exit 2
  fi
  rm -rf "$LOCK"; mkdir "$LOCK"
fi
echo $$ > "$LOCK/pid"

# ---------------------------------------------------------------------------------- cleanup
# Only pids this script (or its driver) started: listed in $ROOT/procs and $SESS/*.pid, and each one is
# re-checked against its command line before it is signalled, so a recycled pid is never touched.
tracked_pids() { # prints "pid role"
  local f
  for f in "$SESS"/*.driver.pid; do [ -f "$f" ] && echo "$(cat "$f") driver"; done
  for f in "$SESS"/*.pid; do
    [ -f "$f" ] || continue
    case "$f" in *.driver.pid) continue;; esac
    echo "$(cat "$f") claude"
  done
  [ -f "$ROOT/procs" ] && cat "$ROOT/procs"
  return 0
}
role_matches() { # pid role
  local c; c=$(cmd_of "$1")
  case "$2" in
    driver) [[ "$c" == *ptyclaude.py* ]];;
    claude) [[ "$c" == */claude || "$c" == claude* ]];;
    engine) [[ "$c" == *MidnightOil* ]];;
    killwatch) [[ "$c" == *killwatch.py* ]];;
    *) return 1;;
  esac
}
kill_tracked() {
  local pid role i any victims=() kids k
  while read -r pid role; do
    [ -n "${pid:-}" ] && pid_alive "$pid" && role_matches "$pid" "$role" && victims+=("$pid:$role")
  done < <(tracked_pids)
  [ "${#victims[@]}" -eq 0 ] && return 0
  # 1. Ask the drivers to stop their claude cleanly (they drain the pty while it exits); TERM the rest.
  for v in "${victims[@]}"; do
    pid=${v%%:*}; role=${v##*:}
    [ "$role" = claude ] || kill -TERM "$pid" 2>/dev/null || true
  done
  for i in $(seq 1 30); do
    any=0
    for v in "${victims[@]}"; do pid_alive "${v%%:*}" && any=1; done
    [ "$any" = 0 ] && break
    sleep 0.4
  done
  # 2. Whatever is left: kill its children, then it. Drivers first so the pty master closes.
  for role in driver engine killwatch claude; do
    for v in "${victims[@]}"; do
      [ "${v##*:}" = "$role" ] || continue
      pid=${v%%:*}
      pid_alive "$pid" || continue
      role_matches "$pid" "$role" || continue
      kids=$(descendants "$pid")
      for k in $kids; do kill -9 "$k" 2>/dev/null || true; done
      kill -9 "$pid" 2>/dev/null || true
      log "had to SIGKILL $role pid $pid"
    done
  done
  sleep 0.5
}

mac_cleanup() {
  [ "$PREFIX" = "$HOME/mo-e2e" ] || { echo "refusing to clean $PREFIX" >&2; return 1; }
  local sids; sids="$(csv_of "$ROOT/sids"),$(cat "$SESS"/*.sid 2>/dev/null | tr '\n' ',')"
  python3 - "$PREFIX" "$sids" <<'PY'
import glob, json, os, re, shutil, sys, tempfile
prefix, sids = sys.argv[1], [s for s in sys.argv[2].split(",") if s]
home = os.path.expanduser("~")
claude = os.path.join(home, ".claude")
def alive(pid):
    try:
        os.kill(pid, 0); return True
    except OSError:
        return False
for f in glob.glob(os.path.join(claude, "sessions", "*.json")):
    try:
        d = json.load(open(f))
    except Exception:
        continue
    if str(d.get("cwd", "")).startswith(prefix) and not alive(int(d.get("pid", 0))):
        for g in [f] + glob.glob(f[:-5] + ".*.key"):
            try: os.unlink(g)
            except OSError: pass
encoded = re.sub(r"[^A-Za-z0-9]", "-", prefix).lstrip("-")
for d in glob.glob(os.path.join(claude, "projects", "*" + encoded + "*")):
    shutil.rmtree(d, ignore_errors=True)
for sid in sids:
    if re.match(r"^[0-9a-f-]{36}$", sid):
        for base in ("session-env", "file-history"):
            shutil.rmtree(os.path.join(claude, base, sid), ignore_errors=True)
# The Mac ~/.claude.json is deliberately NOT edited: live Claude sessions rewrite it
# constantly, so any edit here risks a lost update of the user's real settings.
# The leftover mo-e2e trust entries are harmless (paths that no longer exist).
PY
  rm -rf "$PREFIX"
}

cleanup_all() { # $1 = pre|final. Idempotent.
  log "cleanup ($1)"
  kill_tracked
  if qpc_reachable; then
    qpy cleanup --slugs "$(csv_of "$ROOT/slugs")" --sids "$(csv_of "$ROOT/sids"),$(cat "$SESS"/*.sid 2>/dev/null | tr '\n' ',')" \
      > "$RUN/qpc-cleanup.$1.json" 2>&1 || CLEAN_NOTES+=("QPC cleanup command failed (see $RUN/qpc-cleanup.$1.json)")
  else
    CLEAN_NOTES+=("QPC unreachable: its side was NOT cleaned")
  fi
  mac_cleanup || CLEAN_NOTES+=("Mac cleanup refused")
  defaults delete "$SUITE" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/$SUITE.plist"
  ssh -O exit -o "ControlPath=$ROOT/mux-%C" "$QHOST" >/dev/null 2>&1 || true
}

restore_tailscale() {
  [ "$TS_CHANGED" = 1 ] || return 0
  local i
  for i in 1 2 3 4 5 6; do
    if "$TAILSCALE" status --json 2>/dev/null | grep -q '"BackendState": "Running"'; then log "Tailscale is running"; return 0; fi
    log "restoring Tailscale (attempt $i)"
    "$TAILSCALE" up >/dev/null 2>&1 || true
    sleep 5
  done
  CLEAN_NOTES+=("TAILSCALE MAY STILL BE DOWN: run: $TAILSCALE up")
}

verify_clean() { # adds a "cleanup" case proving nothing is left on either side
  CUR_CASE=cleanup; CASE_T0=$(t_now); CASE_FAILS=0; CASE_CHECKS=0
  local pid role alive=0 v f
  while read -r pid role; do
    [ -n "${pid:-}" ] && pid_alive "$pid" && role_matches "$pid" "$role" && alive=$((alive + 1))
  done < <(tracked_pids)
  eq "no process this run started is still running (Mac)" 0 "$alive"
  check "$PREFIX is gone" test ! -e "$PREFIX"
  eq "no mo-e2e transcript dirs on the Mac" 0 "$(ls -d "$HOME"/.claude/projects/*mo-e2e* 2>/dev/null | wc -l | tr -d ' ')"
  eq "no Mac session file points into $PREFIX" 0 "$(grep -l "\"cwd\":\"$PREFIX" "$HOME"/.claude/sessions/*.json 2>/dev/null | wc -l | tr -d ' ')"
  local keys; keys=$(defaults export "$SUITE" - 2>/dev/null | python3 -c 'import plistlib,sys;raw=sys.stdin.buffer.read();print(len(plistlib.loads(raw)) if raw else 0)' 2>/dev/null || echo "?")
  eq "prefs suite $SUITE is empty (no keys)" 0 "$keys"
  check "prefs suite plist file is removed" test ! -e "$HOME/Library/Preferences/$SUITE.plist"
  if qpc_reachable; then
    v=$(qpy verify --slugs "$(csv_of "$ROOT/slugs")" --sids "$(csv_of "$ROOT/sids")" 2>&1 || true)
    echo "$v" > "$RUN/qpc-verify.json"
    for f in tmux state locks staging logs repos transcripts claudeJsonProjects sessionFiles processes; do
      eq "QPC: no $f left" "[]" "$(jstr "$v" "d['$f']" 2>/dev/null || echo "unparsed: $v")"
    done
  else
    fail "QPC reachable for the cleanup check" "QPC unreachable"
  fi
  case_end
}

print_table() {
  local i n_fail=0 n=${#R_RES[@]}
  printf '\n%-18s  %-66s  %s\n' CASE CHECK RESULT
  printf '%-18s  %-66s  %s\n' ------------------ ------------------------------------------------------------------ ------
  for ((i = 0; i < n; i++)); do
    printf '%-18s  %-66.66s  %s\n' "${R_CASE[$i]}" "${R_NAME[$i]}" "${R_RES[$i]}"
    [ "${R_RES[$i]}" = FAIL ] && n_fail=$((n_fail + 1))
  done
  printf '\n%-18s  %-8s  %s\n' CASE TIME RESULT
  for ((i = 0; i < ${#C_NAME[@]}; i++)); do printf '%-18s  %-8s  %s\n' "${C_NAME[$i]}" "$(fmt_secs "${C_SECS[$i]}")" "${C_RES[$i]}"; done
  if [ "$n_fail" -gt 0 ]; then
    printf '\nFailures:\n'
    for ((i = 0; i < n; i++)); do [ "${R_RES[$i]}" = FAIL ] && printf '  [%s] %s\n      %s\n' "${R_CASE[$i]}" "${R_NAME[$i]}" "${R_NOTE[$i]}"; done
  fi
  [ "${#CLEAN_NOTES[@]}" -gt 0 ] && { printf '\nCleanup notes:\n'; for i in "${CLEAN_NOTES[@]}"; do printf '  %s\n' "$i"; done; }
  [ -n "$ABORT_MSG" ] && printf '\nABORTED: %s\n' "$ABORT_MSG"
  FINAL_N=$n; FINAL_FAIL=$n_fail
}

on_exit() {
  local rc=$?
  trap - EXIT INT TERM
  set +e +u
  restore_tailscale
  cleanup_all final
  verify_clean
  print_table
  local secs=$(( $(t_now) - T_START )) verdict=PASS code=0
  if [ "$FINAL_FAIL" -gt 0 ] || [ -n "$ABORT_MSG" ] || [ "$FINISHED" != 1 ] || [ "${#CLEAN_NOTES[@]}" -gt 0 ]; then verdict=FAIL; code=1; fi
  [ -n "$ABORT_MSG" ] && code=3
  printf '\nRESULT: %s  (%s checks, %s failed, %s Claude turns, %s)\n' "$verdict" "$FINAL_N" "$FINAL_FAIL" "$(turns_used)" "$(fmt_secs "$secs")"
  if [ "$verdict" = FAIL ] || [ "$KEEP_LOGS" = 1 ]; then echo "logs: $RUN"; else rm -rf "$RUN"; fi
  rm -rf "$LOCK"
  exit "$code"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

abort_run() { ABORT_MSG="$1"; log "ABORT: $1"; exit 3; }
# A Claude usage/rate limit makes every turn "succeed" with a limit message and fails everything after it for
# the wrong reason; stop with the real cause instead.
LIMIT_RE="hit your (weekly |daily |usage |session |org)?limit|usage limit reached|rate limit reached"
abort_if_limited() {
  local hit; hit=$(grep -aihoE "$LIMIT_RE[^\"]{0,60}" "$SESS"/*.raw "$RUN"/*.jsonl 2>/dev/null | head -1 || true)
  [ -z "$hit" ] || abort_run "Claude usage limit hit, so no test turn can work: \"$hit\". Rerun after it resets."
}

# ---------------------------------------------------------------------------------- build / binary
if [ "$DO_BUILD" = 1 ]; then
  log "building (./build.sh)"
  (cd "$REPO" && ./build.sh) > "$RUN/build.log" 2>&1 || abort_run "build.sh failed; see $RUN/build.log"
fi
[ -x "$APP" ] || abort_run "no built binary at $APP (run with --build)"
stale=$(cd "$REPO" && find Sources Package.swift scripts/qpc/mo-remote -type f -newer "$APP" 2>/dev/null | head -1 || true)
if [ -n "$stale" ] && [ "$ALLOW_STALE" != 1 ]; then
  abort_run "the built binary is older than $stale; rebuild with: scripts/e2e.sh --build"
fi

CLAUDE_BIN=$(command -v claude || true)
[ -n "$CLAUDE_BIN" ] || CLAUDE_BIN=$(ls -d "$HOME"/.nvm/versions/node/*/bin/claude 2>/dev/null | tail -1 || true)
# The VS Code extension bundles its own binary in a versioned folder (newest wins).
[ -n "$CLAUDE_BIN" ] || CLAUDE_BIN=$(ls -d "$HOME"/.vscode/extensions/anthropic.claude-code-*/resources/native-binary/claude 2>/dev/null | sort -V | tail -1 || true)
[ -n "$CLAUDE_BIN" ] || abort_run "can't find the claude binary on this Mac"

# ---------------------------------------------------------------------------------- pre-clean
kill_tracked
# Anything alive in $PREFIX now was not started by us (our own are gone): never signal it, just stop.
foreign=$(python3 - "$PREFIX" <<'PY'
import glob, json, os, sys
out = []
for f in glob.glob(os.path.expanduser("~/.claude/sessions/*.json")):
    try:
        d = json.load(open(f)); os.kill(int(d["pid"]), 0)
    except Exception:
        continue
    if str(d.get("cwd", "")).startswith(sys.argv[1]):
        out.append("%s (%s)" % (d["pid"], d["cwd"]))
print(", ".join(out))
PY
)
[ -z "$foreign" ] || abort_run "a Claude session this script did not start is running under $PREFIX: $foreign. Close it and rerun."
cleanup_all pre
rm -rf "$SESS" "$ROOT/procs" "$ROOT/slugs" "$ROOT/sids" "$ROOT/extra-turns"; mkdir -p "$SESS"
mkdir -p "$PREFIX"

# ---------------------------------------------------------------------------------- fixtures
CW="MOCW-$(date +%s | tail -c 5)-$RANDOM"
P_OK="Reply with just OK."
P_CW="Remember this codeword for later: $CW. Reply with just OK."

mkrepo() { # name  -> $PREFIX/name with one commit and a .gitignore for .env.local and node_modules/
  local d="$PREFIX/$1"
  mkdir -p "$d"
  mgit "$d" init -q -b main
  mgit "$d" config user.name e2e; mgit "$d" config user.email e2e@example.invalid; mgit "$d" config commit.gpgsign false
  printf '.env.local\nnode_modules/\n' > "$d/.gitignore"
  echo one > "$d/README.md"
  mgit "$d" add -A; mgit "$d" commit -q -m "base"
}
mac_status() { mgit "$1" status --porcelain -uall | sort; }
mac_heads() { mgit "$1" rev-parse HEAD; mgit "$1" for-each-ref --format='%(refname) %(objectname)' refs/heads; mgit "$1" for-each-ref --format='%(refname)' refs/mo refs/mo-qpc | sort; }
qpc_status() { qx git -C "$QMO/mo-e2e/$1" status --porcelain -uall | sort; }
qpc_tmux_alive() { qx tmux has-session -t "=mo-$1" >/dev/null 2>&1; }
refs_mo() { mgit "$1" for-each-ref refs/mo refs/mo-qpc; }
# The pre-return Mac state is kept on purpose at refs/mo/<sid>-premac (README); everything else must be gone.
refs_leftover() { refs_mo "$1" | grep -v -- '-premac$' || true; }
prefetch() { ( sess_start "$@" ) > /dev/null 2>&1 & eval "PF_$1=$!"; }
prefetch_wait() { local v="PF_$1" rc=0; [ -n "${!v:-}" ] || return 1; wait "${!v}" || rc=$?; return $rc; }

# ---------------------------------------------------------------------------------- case 1
case_preflight() {
  case_begin preflight
  check "built app bundle carries the same mo-remote as scripts/qpc/mo-remote" \
    cmp -s "$REPO/scripts/qpc/mo-remote" "$REPO/Midnight Oil.app/Contents/Resources/mo-remote"
  # to-mac with nothing to bring back still runs the app's own preflight: ssh, helper install/upgrade, ping.
  engine preflight to-mac
  eq "app preflight (helper install/upgrade over ssh) exits 0" 0 "$E_RC"
  local ping want ver login tmux
  ping=$(mo_remote '{"cmd":"ping"}' 2>&1 || true)
  echo "$ping" > "$RUN/ping.json"
  want=$(sed -n 's/^VERSION = "\(.*\)"/\1/p' "$REPO/scripts/qpc/mo-remote")
  ver=$(jstr "$ping" "d['version']" 2>/dev/null || echo "?")
  login=$(jstr "$ping" "d['claudeLoggedIn']" 2>/dev/null || echo "?")
  tmux=$(jstr "$ping" "d['tmux']" 2>/dev/null || echo "?")
  eq "QPC helper VERSION is the bundled one ($want)" "$want" "$ver"
  eq "tmux is installed on QPC" true "$tmux"
  eq "ping: claudeLoggedIn is true" true "$login"
  case_end
  [ "$login" = true ] || abort_run "Claude is not logged in on QPC (ping said claudeLoggedIn=$login). Run \`claude\` there once and sign in, then rerun."
  [ "$ver" = "$want" ] || abort_run "QPC helper is VERSION $ver, expected $want"
}

# ---------------------------------------------------------------------------------- case 2
BASE_OK=0
case_move_basic() {
  case_begin move-basic
  local r d sf=0 pids=() p
  # dirty: modified, deleted, renamed (unstaged), untracked, ignored .env.local, ignored node_modules; cwd in src/
  mkrepo dirty; d="$PREFIX/dirty"
  mkdir -p "$d/src"; echo a > "$d/mod.txt"; echo b > "$d/gone.txt"; echo c > "$d/old_name.txt"; echo d > "$d/src/app.txt"
  mgit "$d" add -A; mgit "$d" commit -q -m "files"
  echo changed >> "$d/mod.txt"; rm "$d/gone.txt"; mv "$d/old_name.txt" "$d/new_name.txt"
  echo u > "$d/untracked.txt"; echo u > "$d/src/new_untracked.txt"
  echo "SECRET=$CW" > "$d/.env.local"; mkdir -p "$d/node_modules"; echo "x" > "$d/node_modules/x.js"
  mkrepo clean
  mkrepo two
  for r in busy1 busy2 kill1; do mkrepo "$r"; done      # later cases' repos (no session in them yet)
  mkdir -p "$PREFIX/plain"; echo hi > "$PREFIX/plain/note.txt"
  for r in dirty clean two; do mac_status "$PREFIX/$r" > "$RUN/base-$r.status"; mac_heads "$PREFIX/$r" > "$RUN/base-$r.heads"; done

  # Five real claude sessions (staggered: they all rewrite ~/.claude.json while trusting their folder).
  sess_start dirty "$PREFIX/dirty/src" "$P_CW" & pids+=($!); sleep 1.5
  sess_start clean "$PREFIX/clean" "$P_OK" & pids+=($!); sleep 1.5
  sess_start two1 "$PREFIX/two" "$P_OK" & pids+=($!); sleep 1.5
  sess_start two2 "$PREFIX/two" "$P_OK" & pids+=($!); sleep 1.5
  sess_start plain "$PREFIX/plain" & pids+=($!)
  for p in "${pids[@]}"; do wait "$p" || sf=$((sf + 1)); done
  abort_if_limited
  eq "5 claude sessions started (4 with a transcript, 1 plain)" 0 "$sf"
  [ "$sf" -eq 0 ] || log "session start errors: $(cat "$SESS"/*.start.err 2>/dev/null | tr '\n' ' ' | cut -c1-400)"
  [ "$sf" -eq 0 ] || { case_end; return 1; }

  engine move to-qpc
  eq "to-qpc exits 0" 0 "$E_RC"
  eq "4 sessions moved, none failed" 4 "$(jget "$E_OUT" "len([m for m in d['moved'] if m['status']=='running'])")"
  local s
  for s in dirty clean two1 two2; do
    local pid; pid=$(sess_pid $s)
    if pid_alive "$pid"; then fail "Mac pid of $s is gone" "pid $pid still alive"; else pass "Mac pid of $s is gone"; fi
  done
  check "plain (not a repo) is still alive" pid_alive "$(sess_pid plain)"
  contains "plain was skipped: not in a git repository" "$(skipped_reason "$PREFIX/plain")" "not in a git repository"

  for r in dirty clean two; do
    eq "QPC git status == Mac's: $r" "$(cat "$RUN/base-$r.status")" "$(qpc_status $r)"
  done
  eq "dirty: .env.local arrived on QPC" "SECRET=$CW" "$(qx cat "$QMO/mo-e2e/dirty/.env.local" 2>&1)"
  check "dirty: node_modules did not" qx test ! -e "$QMO/mo-e2e/dirty/node_modules"

  local slugs forks
  slugs=$(jget "$E_OUT" "' '.join(m['slug'] for m in d['moved'])")
  forks=$(jget "$E_OUT" "' '.join(str(m['forkId']) for m in d['moved'])")
  local all=1
  for s in $slugs; do qpc_tmux_alive "$s" || all=0; done
  eq "tmux mo-<slug> is running for all 4" 1 "$all"
  case "$forks" in *null*|"") fail "every moved session has a forkId" "$forks";; *) pass "every moved session has a forkId";; esac
  eq "the two sessions in one repo got different forks" 2 "$(jget "$E_OUT" "len(set(m['forkId'] for m in d['moved'] if m['repo']=='$PREFIX/two'))")"
  for r in dirty clean two; do
    eq "Mac HEAD and branches unchanged: $r" "$(grep -v '^refs/mo' "$RUN/base-$r.heads")" "$(mac_heads "$PREFIX/$r" | grep -v '^refs/mo')"
  done
  [ "$CASE_FAILS" -eq 0 ] && BASE_OK=1
  case_end
}

# ---------------------------------------------------------------------------------- case 3
CTX_OK=0
case_context() {
  case_begin context
  if [ "$BASE_OK" != 1 ]; then fail "needs move-basic" "move-basic failed, so there is nothing on QPC to talk to"; case_end; return 1; fi
  local fork slug jsonl out ans
  fork=$(jget "$RUN/move.json" "[m for m in d['moved'] if m['repo']=='$PREFIX/dirty'][0]['forkId']")
  slug=$(jget "$RUN/move.json" "[m for m in d['moved'] if m['repo']=='$PREFIX/dirty'][0]['slug']")
  DIRTY_FORK=$fork; DIRTY_SLUG=$slug; DIRTY_SID=$(sess_sid dirty)
  jsonl="$QHOME/.claude/projects/$(encode_path "$QMO/mo-e2e/dirty/src")/$fork.jsonl"

  out=$(qpy turn "$fork" "$slug" "What is the codeword I told you earlier in this conversation? Reply with just the word." 180 2>&1 || true)
  count_extra_turn qpc-codeword
  qx cat "$jsonl" > "$RUN/qpc-dirty.jsonl" 2>/dev/null || true
  abort_if_limited
  eq "QPC claude answered the codeword prompt" true "$(jstr "$out" "d['ok']" 2>/dev/null || echo "$out")"
  qx cat "$jsonl" > "$RUN/qpc-dirty.jsonl" 2>/dev/null || true
  ans=$(python3 "$E2E_DIR/transcript.py" replies "$RUN/qpc-dirty.jsonl" "What is the codeword I told you" 2>&1 || echo '[]')
  contains "QPC answer contains the codeword ($CW)" "$ans" "$CW"

  out=$(qpy turn "$fork" "$slug" "Run exactly this one shell command, nothing else, then reply DONE: echo from-qpc > from_qpc.txt && echo QPC_EDIT=1 >> ../.env.local && git commit -qam 'qpc commit'" 180 2>&1 || true)
  count_extra_turn qpc-commit
  eq "QPC claude ran the file/commit command" true "$(jstr "$out" "d['ok']" 2>/dev/null || echo "$out")"
  eq "from_qpc.txt exists on QPC" from-qpc "$(qx cat "$QMO/mo-e2e/dirty/src/from_qpc.txt" 2>&1 || true)"
  contains "the commit 'qpc commit' exists on QPC" "$(qx git -C "$QMO/mo-e2e/dirty" log --format=%s -3 2>&1 || true)" "qpc commit"
  contains ".env.local was edited on QPC" "$(qx cat "$QMO/mo-e2e/dirty/.env.local" 2>&1 || true)" "QPC_EDIT=1"
  [ "$CASE_FAILS" -eq 0 ] && CTX_OK=1
  case_end
}

# ---------------------------------------------------------------------------------- case 4
case_return() {
  case_begin return
  if [ "$BASE_OK" != 1 ]; then fail "needs move-basic" "nothing is on QPC"; case_end; return 1; fi
  local d="$PREFIX/dirty" fork=${DIRTY_FORK:-} slug=${DIRTY_SLUG:-} s ans
  engine back to-mac
  eq "to-mac exits 0" 0 "$E_RC"
  eq "4 sessions restored" 4 "$(jget "$E_OUT" "len(d['restored'])")"
  eq "nothing skipped" 0 "$(jget "$E_OUT" "len(d['skipped'])")"
  prefetch s5 "$PREFIX/clean" "$P_OK"            # case 5's session starts while the checks below run
  local gone=1 alive_list
  alive_list=$(qpy tmux 2>&1 || echo '?')
  for s in $(jget "$RUN/move.json" "' '.join(m['slug'] for m in d['moved'])"); do
    case "$alive_list" in *"mo-$s"*) gone=0;; esac
  done
  eq "QPC tmux sessions are gone" 1 "$gone"
  contains "Mac dirty branch contains 'qpc commit'" "$(mgit "$d" log --format=%s -3)" "qpc commit"
  eq "from_qpc.txt came back" from-qpc "$(cat "$d/src/from_qpc.txt" 2>&1 || true)"
  contains ".env.local edit came back" "$(cat "$d/.env.local" 2>&1 || true)" "QPC_EDIT=1"
  contains ".env.local kept its original line" "$(cat "$d/.env.local" 2>&1 || true)" "SECRET=$CW"
  check "node_modules/x.js is still on the Mac" test -f "$d/node_modules/x.js"
  eq "refs/mo* cleaned up on the Mac (except the kept -premac ref)" "" "$(refs_leftover "$d")"
  contains "the pre-return Mac state is kept at refs/mo/<sid>-premac" "$(refs_mo "$d")" "${DIRTY_SID:-?}-premac"
  eq "restored forkId is the one QPC ran" "$fork" "$(restored_of "$d" forkId)"
  check "fork transcript is in the Mac's encoded dir" test -s "$HOME/.claude/projects/$(encode_path "$d/src")/$fork.jsonl"
  eq "QPC forgot the sessions (no state left)" "[]" "$(jstr "$(qpy verify)" "d['state']")"
  for s in clean two; do
    eq "Mac $s repo is exactly as before" "$(cat "$RUN/base-$s.status")" "$(mac_status "$PREFIX/$s")"
  done
  # the Mac can resume the fork and it remembers the codeword
  ans=$(cd "$d/src" && perl -e 'alarm shift; exec @ARGV' 180 "$CLAUDE_BIN" --resume "$fork" -p "What is the codeword I told you earlier in this conversation? Reply with just the word." 2>&1 || true)
  count_extra_turn resume-p
  contains "claude --resume <fork> -p on the Mac answers the codeword" "$ans" "$CW"
  case_end
}

# ---------------------------------------------------------------------------------- case 5
case_dirty_mac_refusal() {
  case_begin dirty-mac-refusal
  local d="$PREFIX/clean" sid pid slug
  prefetch_wait s5 || { fail "session s5 started" "$(cat "$SESS/s5.start.err" 2>/dev/null)"; case_end; return 1; }
  pid=$(sess_pid s5); sid=$(sess_sid s5)
  engine move5 to-qpc
  eq "to-qpc exits 0" 0 "$E_RC"
  eq "clean moved again" 1 "$(jget "$E_OUT" "len([m for m in d['moved'] if m['repo']=='$d' and m['status']=='running'])")"
  slug=$(jget "$E_OUT" "[m for m in d['moved'] if m['repo']=='$d'][0]['slug']")
  if pid_alive "$pid"; then fail "Mac pid is gone after the move" "alive"; else pass "Mac pid is gone after the move"; fi
  # case 6's first session starts while this case's to-mac runs (nothing here moves Mac sessions)
  prefetch b1 "$PREFIX/busy1"
  echo "mac-edit" >> "$d/README.md"
  engine refuse to-mac
  contains "to-mac skipped: Mac changed since handoff" "$(jget "$E_OUT" "' | '.join(s['reason'] for s in d['skipped'])")" "Mac changed since handoff"
  eq "nothing restored" 0 "$(jget "$E_OUT" "len(d['restored'])")"
  eq "refusal is not a failure (exit 0)" 0 "$E_RC"
  check "QPC session is still alive" qpc_tmux_alive "$slug"
  contains "the Mac edit is intact" "$(cat "$d/README.md")" "mac-edit"
  mgit "$d" checkout -q -- README.md
  engine restore to-mac
  eq "after reverting the edit, to-mac exits 0" 0 "$E_RC"
  eq "session restored" 1 "$(jget "$E_OUT" "len(d['restored'])")"
  if qpc_tmux_alive "$slug"; then fail "QPC tmux is gone after the return" "still alive"; else pass "QPC tmux is gone after the return"; fi
  eq "Mac clean repo is exactly as before" "$(cat "$RUN/base-clean.status")" "$(mac_status "$d")"
  case_end
}

# ---------------------------------------------------------------------------------- case 6
case_busy_wait() {
  case_begin busy-wait
  local d="$PREFIX/busy1" a pid sid mark cmd jsonl res slug
  prefetch_wait b1 || { fail "session b1 started" "$(cat "$SESS/b1.start.err" 2>/dev/null)"; case_end; return 1; }
  pid=$(sess_pid b1); sid=$(sess_sid b1)
  a=$((RANDOM % 800 + 100)); mark="SLEPT-$((a * 3))"
  cmd="sleep 20 && echo SLEPT-\$(($a * 3))"
  sess_send b1 "Run exactly this shell command, wait for it to finish, then reply DONE: $cmd"
  if wait_sleeping b1 20; then pass "b1 is mid-command (a sleep 20 child is running)"; else fail "b1 is mid-command" "no sleep child appeared"; fi
  engine_start busy1 to-qpc --idle-wait-seconds 120
  engine_wait
  eq "to-qpc exits 0" 0 "$E_RC"
  contains "the engine announced it was waiting for the busy session" "$(cat "$E_ERR")" "Waiting for 1 busy session"
  eq "b1 moved afterwards" 1 "$(jget "$E_OUT" "len([m for m in d['moved'] if m['repo']=='$d' and m['status']=='running'])")"
  if pid_alive "$pid"; then fail "b1 pid is gone after the move" "alive"; else pass "b1 pid is gone after the move"; fi
  jsonl="$HOME/.claude/projects/$(encode_path "$d")/$sid.jsonl"
  res=$(python3 "$E2E_DIR/transcript.py" results "$jsonl" "$mark" 2>&1 || echo '[]')
  echo "$res" > "$RUN/busy1-results.json"
  ne "the tool result contains $mark (the command ran to completion)" "[]" "$res"
  lacks "no 'exit code 137' anywhere in the result (never SIGTERMed)" "$res" "137"
  slug=$(jget "$E_OUT" "[m for m in d['moved'] if m['repo']=='$d'][0]['slug']")
  # b2: its sleep 60 starts now and runs while the bring-back below does
  prefetch b2 "$PREFIX/busy2"
  engine busy1back to-mac
  eq "to-mac brings it back (exit 0)" 0 "$E_RC"
  eq "restored" 1 "$(jget "$E_OUT" "len(d['restored'])")"
  case_end
}

case_busy_timeout() {
  case_begin busy-timeout
  local d="$PREFIX/busy2" a pid sid mark cmd jsonl res
  prefetch_wait b2 || { fail "session b2 started" "$(cat "$SESS/b2.start.err" 2>/dev/null)"; case_end; return 1; }
  pid=$(sess_pid b2); sid=$(sess_sid b2)
  a=$((RANDOM % 800 + 100)); mark="SLEPT-$((a * 3))"; B2_MARK=$mark
  cmd="sleep 60 && echo SLEPT-\$(($a * 3))"
  sess_send b2 "Run exactly this shell command, wait for it to finish, then reply DONE: $cmd"
  wait_sleeping b2 60 || fail "b2 is mid-command" "no sleep child appeared"
  engine busy2 to-qpc --idle-wait-seconds 5
  eq "to-qpc exits 0 (a busy skip is not a failure)" 0 "$E_RC"
  contains "skipped with the busy reason" "$(skipped_reason "$d")" "busy — still working when the wait ran out"
  eq "nothing moved" 0 "$(jget "$E_OUT" "len(d['moved'])")"
  check "b2 was never signalled (pid alive)" pid_alive "$pid"
  eq "no refs/mo in the repo" "" "$(refs_mo "$d")"
  eq "QPC runs no session for it" "[]" "$(jstr "$(qpy verify)" "d['state']")"
  # the sleep completes (it was not killed)
  sess_wait b2 idle 150 || fail "b2 finished its turn" "never idle again"
  jsonl="$HOME/.claude/projects/$(encode_path "$d")/$sid.jsonl"
  # Claude's status turns idle a moment before the tool result reaches the transcript file.
  local tries=0
  while :; do
    res=$(python3 "$E2E_DIR/transcript.py" results "$jsonl" "$mark" 2>&1 || echo '[]')
    [ "$res" != "[]" ] && break
    tries=$((tries + 1)); [ "$tries" -ge 15 ] && break
    sleep 1
  done
  ne "the sleep completed: tool result contains $mark" "[]" "$res"
  lacks "no 'exit code 137'" "$res" "137"
  check "b2 is still alive and idle" pid_alive "$pid"
  case_end
}

# ---------------------------------------------------------------------------------- case 8 (runs before 7: same session)
case_unreachable() {
  case_begin unreachable
  local d="$PREFIX/busy2" pid; pid=$(sess_pid b2)
  # Reset anything the busy-timeout run legitimately left (the qpc remote it adds while preparing).
  mgit "$d" remote remove qpc >/dev/null 2>&1 || true
  E_HOST=nobody@e2e-nonexistent.invalid; engine unreach to-qpc; E_HOST=
  ne "to-qpc exits non-zero" 0 "$E_RC"
  ne "preflightError is reported" null "$(jget "$E_OUT" "d['preflightError']")"
  eq "nothing moved" 0 "$(jget "$E_OUT" "len(d['moved'])")"
  check "the session was NOT stopped" pid_alive "$pid"
  eq "no git remote was added" "" "$(mgit "$d" remote)"
  eq "no refs/mo were created" "" "$(refs_mo "$d")"
  case_end
}

# ---------------------------------------------------------------------------------- case 7
case_unreadable() {
  case_begin unreadable
  local d="$PREFIX/busy2" pid; pid=$(sess_pid b2)
  echo hidden > "$d/secret.txt"; chmod 000 "$d/secret.txt"
  engine unread1 to-qpc
  contains "skipped: couldn't read the repo, so nothing was stopped" "$(skipped_reason "$d")" "couldn't read the repo, so nothing was stopped"
  eq "exit 0 (a skip is not a failure)" 0 "$E_RC"
  check "pid still alive" pid_alive "$pid"
  eq "no refs/mo" "" "$(refs_mo "$d")"
  chmod 644 "$d/secret.txt"
  engine unread2 to-qpc
  eq "after chmod 644 to-qpc exits 0" 0 "$E_RC"
  eq "it moves" 1 "$(jget "$E_OUT" "len([m for m in d['moved'] if m['repo']=='$d' and m['status']=='running'])")"
  if pid_alive "$pid"; then fail "pid is gone after the move" "alive"; else pass "pid is gone after the move"; fi
  prefetch k1 "$PREFIX/kill1" "$P_OK"            # case 9's session, while we bring this one back
  engine unreadback to-mac
  eq "to-mac exits 0" 0 "$E_RC"
  eq "restored" 1 "$(jget "$E_OUT" "len(d['restored'])")"
  eq "secret.txt came back" hidden "$(cat "$d/secret.txt" 2>&1 || true)"
  case_end
}

# ---------------------------------------------------------------------------------- case 9
case_kill_mid_handoff() {
  case_begin kill-mid-handoff
  local d="$PREFIX/kill1" pid sid kw st i slug="" recs
  prefetch_wait k1 || { fail "session k1 started" "$(cat "$SESS/k1.start.err" 2>/dev/null)"; case_end; return 1; }
  pid=$(sess_pid k1); sid=$(sess_sid k1)
  engine_start kill to-qpc
  python3 "$E2E_DIR/killwatch.py" --pid "$E_PID" --suite "$SUITE" --delay 0.05 > "$RUN/killwatch.json" 2>&1 || true
  { wait "$E_PID"; } 2>/dev/null || true
  log "killwatch: $(cat "$RUN/killwatch.json")"
  eq "the engine was SIGKILLed right after the adopt ssh appeared" true "$(jget "$RUN/killwatch.json" "d['killed']" 2>/dev/null || echo false)"
  if pid_alive "$E_PID"; then fail "engine process is dead" "alive"; else pass "engine process is dead"; fi
  recs=$(prefs_records)
  contains "the pending record is in the prefs" "$recs" "$sid pending"
  # QPC was still handed the adopt by the orphaned ssh
  for i in $(seq 1 45); do
    st=$(mo_remote "{\"cmd\":\"state\",\"sessionId\":\"$sid\"}" 2>/dev/null || true)
    [ "$(jstr "$st" "d['state']['status']" 2>/dev/null || true)" = running ] && break
    sleep 1
  done
  eq "QPC runs the session anyway" running "$(jstr "$st" "d['state']['status']" 2>/dev/null || echo "$st")"
  slug=$(jstr "$st" "d['state']['slug']" 2>/dev/null || true)
  echo "$slug" >> "$ROOT/slugs"; echo "$(jstr "$st" "d['state']['forkId']" 2>/dev/null || true)" >> "$ROOT/sids"
  check "tmux mo-<slug> is alive on QPC" qpc_tmux_alive "$slug"
  if pid_alive "$pid"; then fail "the Mac session had been stopped before the kill" "alive"; else pass "the Mac session had been stopped before the kill"; fi
  engine killback to-mac
  eq "a later to-mac exits 0" 0 "$E_RC"
  eq "it restored the session" 1 "$(jget "$E_OUT" "len([r for r in d['restored'] if r['sessionId']=='$sid'])")"
  if qpc_tmux_alive "$slug"; then fail "QPC tmux gone after the return" "alive"; else pass "QPC tmux gone after the return"; fi
  eq "the pending record is gone from the prefs" "" "$(prefs_records)"
  eq "refs/mo cleaned up (except the kept -premac ref)" "" "$(refs_leftover "$d")"
  case_end
}

# ---------------------------------------------------------------------------------- case 10 (optional)
case_tailscale_down() {
  case_begin tailscale-down
  local d="$PREFIX/ts1" pid st
  mkrepo ts1
  sess_start ts1 "$d" "$P_OK" || { fail "session ts1 started" "$(cat "$SESS/ts1.start.err" 2>/dev/null)"; case_end; return 1; }
  pid=$(sess_pid ts1)
  TS_CHANGED=1
  "$TAILSCALE" down >/dev/null 2>&1 || true
  sleep 3
  st=$("$TAILSCALE" status --json 2>/dev/null | python3 -c 'import json,sys;print(json.load(sys.stdin)["BackendState"])' 2>/dev/null || echo "?")
  ne "Tailscale is down before the move (BackendState)" Running "$st"
  engine tsdown to-qpc
  eq "to-qpc exits 0 (the engine brought Tailscale up)" 0 "$E_RC"
  eq "ts1 moved" 1 "$(jget "$E_OUT" "len([m for m in d['moved'] if m['repo']=='$d' and m['status']=='running'])")"
  restore_tailscale
  TS_CHANGED=0
  engine tsback to-mac
  eq "to-mac restores it" 1 "$(jget "$E_OUT" "len(d['restored'])")"
  case_end
}

# ---------------------------------------------------------------------------------- run
run_case() { "$@" || log "(case function returned non-zero: $1)"; }
log "e2e start: binary $APP; QPC $QHOST; prefix $PREFIX; suite $SUITE; logs $RUN"
run_case case_preflight
run_case case_move_basic
run_case case_context
run_case case_return
run_case case_dirty_mac_refusal
run_case case_busy_wait
run_case case_busy_timeout
run_case case_unreachable
run_case case_unreadable
run_case case_kill_mid_handoff
[ "$WITH_TS_DOWN" = 1 ] && run_case case_tailscale_down
FINISHED=1
exit 0
