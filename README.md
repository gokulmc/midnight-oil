# Midnight Oil

**Close your MacBook. Keep working from your phone.**

A macOS menu bar app that keeps a MacBook awake with the lid shut, so
[Claude Code Remote Control](https://code.claude.com/docs/en/remote-control)
sessions stay reachable — with guards so a laptop in a bag can't quietly drain
itself flat.

Menu bar only. Stock `NSMenu`, no Dock icon, no dependencies.


![The Midnight Oil menu](docs/menu.png)


---

## The problem

Close the lid and every Remote Control session shows **Disconnected**. The Mac
isn't crashing and the network is fine — `powerd` names the cause itself:

```
Entering Sleep state due to 'Clamshell Sleep': Using Batt (Charge:92%)
```

The Claude process isn't disconnected so much as **frozen mid-execution**. macOS
even keeps the TCP socket nominally alive (`TCPKeepAlive=active`), which is why
the phone shows a session that cannot answer.

## Why `caffeinate` can't fix it

This is the part most guides get wrong. `caffeinate` and IOKit power assertions
**cannot** defeat clamshell sleep. Apple's clamshell mode requires an external
display, power, and an input device; with only the built-in screen, closing the
lid sleeps the machine regardless of any assertion a userspace process holds.

Measured on the development machine rather than taken on faith: an unrelated app
held a `PreventUserIdleSystemSleep` assertion continuously for **12h23m**, and the
Mac still slept three times inside that window — the exact assertion type
`caffeinate -dimsu` creates.

The only thing that works is the kernel flag:

```
sudo pmset -a disablesleep 1
```

That flag is system-wide, needs root, and **outlives the app that set it** — which
drives most of the design below.

---

## Install

```bash
git clone https://github.com/gokulmc/midnight-oil.git
cd midnight-oil
./build.sh                        # builds + code-signs "Midnight Oil.app"
sudo scripts/install-sudoers.sh   # one-time privilege grant
open "Midnight Oil.app"
```

Requires macOS 14+ and Swift 6. `build.sh` regenerates the app icon, so a fresh
clone needs no binary assets.

### The privilege grant

`install-sudoers.sh` writes a `sudoers.d` drop-in permitting **exactly three
literal commands**, no wildcards:

```
/usr/bin/pmset -a disablesleep 1
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset sleepnow
```

It validates with `visudo -cf` before installing — a malformed sudoers file can
lock you out of `sudo` entirely — and refuses to run if `/etc/sudoers` lacks an
`includedir` directive, since the drop-in would otherwise be silently ignored.

Verified narrow: `sudo -n pmset -a disablesleep 2` is refused.

Undo everything with `sudo scripts/uninstall.sh`.

---

## Usage

Click the lamp in the menu bar and switch on **Keep Awake with Lid Closed**. The
header states the current mode:

| Header | Meaning |
|---|---|
| **Lid-close: Awake** · 3h 12m held | holding — closing the lid won't sleep it |
| **Paused — waiting for power** | a guard tripped; it will re-arm itself |
| **Lid-close: Sleeps** | off — normal macOS behaviour |

### Claude in Chrome

**Open Chrome for Claude** opens claude.ai in the Primary (`Default`) Chrome
profile via `open -n`, so it works whether Chrome is quit, showing another
profile's window, or idling in the background with no windows. The status row
above it says whether the extension's native messaging host
(`claude --chrome-native-host`) is running for your user, checked when the menu
opens. It does not prove the extension is signed in or that a Claude Code session
has selected the browser — use `/chrome` in Claude Code for that.

### Compute on QPC

The **Compute** rows move every live Claude Code session off this Mac and onto
**QPC**, an always-on Ubuntu box on the tailnet, so the work keeps running when the
Mac sleeps, dies or loses signal. Reconnect from Terminal (**Open QPC session**) or
from the phone, where each session appears in Remote Control as `qpc · <name>`.

| Row | What it does |
|---|---|
| **Compute: This Mac** / **QPC · N sessions** | where the sessions are running |
| **Move sessions to QPC** | stops each session here and resumes it on QPC in tmux |
| **Bring sessions back to Mac** | asks the QPC sessions to exit, restores the code and conversation here |
| **Open QPC session ▸** | Terminal on `ssh -t q@qpc tmux attach -t mo-<slug>`; ● shows tmux liveness as of the last menu open |
| **Hand off to QPC before battery sleep** | opt-in; see the caveat below |
| **QPC host…** | `user@host`, default `q@qpc` |

What a move does, per repo (repos in parallel, sessions in one repo share one
snapshot):

1. Preflight: Tailscale is running (it runs `tailscale up` once if stopped), QPC
   answers over ssh, tmux is installed there and **Claude is logged in there**. Any
   failure shows an alert and changes nothing.
2. Skips, with a reason, before anything is stopped: not a git repo, outside `$HOME` (a
   session whose cwd *is* `$HOME` gets its own reason, "in your home folder itself, not inside a
   repo"), no commits, detached HEAD, merge/rebase/cherry-pick in progress, dirty submodules,
   changed Git LFS files, no saved conversation, the repo already has sessions on QPC, or
   online-only Google Drive files (see "Google Drive repos" below).
3. Wait for every session in the repo to be idle (see below), with QPC's first clone running
   in parallel.
4. **Snapshot before stop.** While the sessions are still running and idle, take the full
   snapshot (S1: the whole worktree, uncommitted and untracked files included, as a tree and a
   commit built in a temporary index; about 60 s budget, every git call has a timeout). If S1
   fails, the repo is skipped and **nothing is stopped**: "couldn't read the repo, so nothing was
   stopped: <first line of git's error>". Only after S1 succeeds are the idle states re-checked
   and each session sent SIGTERM (up to 10 s to exit).
5. Snapshot again (S2) now that nothing is writing, and use it. If S2 fails, S1 is used (the
   session was idle at S1, so the gap is seconds) and the summary says "used the pre-stop
   snapshot; the post-stop one failed: …". HEAD, your branches and the real index never move.
   The snapshot lives only at `refs/mo/<sessionId>`.
6. `git push` of that snapshot straight to QPC over the tailnet, only into `refs/mo/*`.
   **Nothing goes to GitHub.** The only GitHub traffic is QPC making its first clone of
   a repo, using its own `gh` login.
7. Git-ignored files (`.env`, `*.local.json`, …) are rsynced to QPC. Regenerable
   directories are left out (`node_modules`, `.venv`, `venv`, `__pycache__`, `.next`,
   `.turbo`, `dist`, `build`, `.build`, `DerivedData`, `Pods`, `target`, `.gradle`,
   `.terraform`, `.DS_Store`, `.stversions`), files over 50 MiB are skipped, and so is
   any directory entry whose contents total over 200 MiB. The summary lists what was left out.
8. The conversation transcript is copied to QPC and QPC runs, detached under
   `systemd-run --user`, `claude --resume <id> --fork-session --remote-control "qpc · <name>"`
   in tmux `mo-<slug>`. The fork gets a new session id; it holds the full history.

**Google Drive repos.** A repo under `~/Library/CloudStorage/` (Google Drive for desktop) can hold
files that are online-only ("dataless": `ls -lO` shows `compressed,dataless`). Reading one blocks
until it downloads and can time out, which makes `git add` fail. A real move once stopped a session
and then failed its snapshot on such a file, so now: (1) before waiting for anything, the repo's
tracked and untracked-but-not-ignored files (`git ls-files -z --cached --others --exclude-standard`,
30 s timeout) are `lstat`ed for the `SF_DATALESS` flag (`st_flags & 0x40000000`; `lstat` is instant
and downloads nothing), and any hit skips the repo: "N file(s) are online-only in Google Drive
(e.g. <path>); make the repo available offline first. Nothing was stopped."; if the listing times
out the move carries on; (2) the pre-stop snapshot (step 4) catches whatever is left, and a git
error that mentions a timeout or a dataless file adds "files may be online-only in Google Drive.
Make them available offline, or keep the repo on local disk." Make the folder "Available offline"
in Finder, or keep the repo on local disk.

**A session mid-turn is never signalled.** SIGTERM would kill the command it is running (a
real move once did, "Exit code 137"), so a move waits for the session to finish its turn
first. The state comes from `status` in `~/.claude/sessions/<pid>.json`; Claude Code's own
values are `idle`, `busy`, `shell` and `waiting`:

| `status` | Meaning | Move |
|---|---|---|
| `idle` | between turns | ready |
| `busy` | model or tool call in flight | wait |
| `shell` | a shell command or background task is running (a `sleep` run by the Bash tool shows this) | wait; SIGTERM would kill it |
| `waiting` | parked on a prompt for you (permission, dialog) | wait; approve it and the move continues |
| missing or unknown | older/odd session file | ready only if neither the transcript nor the status file was written in the last 10 s |

The wait polls every second. The budget is 120 s per move (overall, not per session) for the
menu item, until 10 s before the deadline for the battery hook, and `--idle-wait-seconds N`
(default 120) headless. At most one notification ("Waiting for N busy session(s) to finish
their turn…") is posted. The status is read again right before each SIGTERM; if it flipped
back to busy, the engine keeps waiting and does not signal. A repo moves whole or not at all,
so when the budget runs out every session in it is skipped untouched: "busy — still working
when the wait ran out; try again when it's idle", "waiting for your input", or, for an idle
session whose neighbour was busy, "another session in this repo was still busy…". A session
that is only running a long-lived background command (a dev server) stays `shell` and is
skipped the same way. If a session is idle, gets SIGTERM and still doesn't exit within 10 s,
it is skipped with "didn't stop after being asked; nothing was moved, the session is still
yours on the Mac".

If the Mac dies or sleeps in step 7, between the adopt ssh and its reply, QPC still runs the
session. The Mac writes its record (marked pending) *before* sending adopt, and QPC's state file
keeps the Mac paths, so **reconcile** (at launch, and before every bring-back) rebuilds records
for sessions QPC runs that the Mac lost, and forgets pending records QPC never heard of.

Every ssh, git and rsync call of a handoff shares one multiplexed connection
(`ControlMaster=auto`, `ControlPersist=60`, socket in `/tmp/mo-ssh-<uid>/`, set `MO_NO_SSH_MUX=1`
to turn it off) with `ConnectTimeout=15` and `ServerAliveInterval=5`; the preflight retries once
if the first ssh times out.

Bringing back reverses it: `/exit` into each tmux session, a snapshot on QPC, then on the
Mac the branch fast-forwards to QPC's head and the worktree takes QPC's uncommitted
state, so it shows up as ordinary changes. It refuses (and leaves QPC running) when the
Mac was edited since the move ("Mac changed since handoff"), or is on another branch. The
pre-return Mac state is kept at `refs/mo/<sessionId>-premac`. The notification and the
summary give the forked session id to `claude --resume`.

**One-time QPC setup:**

```
sudo apt-get install -y tmux git-lfs rsync       # as root, once
curl -fsSL https://claude.ai/install.sh | bash   # as q: puts claude at ~/.local/bin/claude
claude                                           # as q: sign in once
gh auth status                                   # as q: needed for the first clone of a GitHub repo
```

Midnight Oil installs and updates its own QPC helper (`~/mo/bin/mo-remote`, shipped in
the app bundle) over ssh whenever its `VERSION` differs. Repos live at `~/mo/<path
relative to your home>`; never at `~/code-mirror`, which is Syncthing's one-way backup.

**Safety:**

- Sessions are stopped on the Mac before they continue on QPC; there are never two
  writers. A session that fails midway is reported with its `claude --resume` id.
- Nothing is pushed to GitHub, and ignored files (secrets included) are copied to QPC
  only, the same exposure the Syncthing mirror already has.
- Everything remote is argv-based; names and paths are validated, never spliced into a
  shell string.

**Battery-floor caveat:** the pre-sleep handoff runs from the battery-floor guard, and
that guard only fires while the hold is on. It does not cover a Mac that dies lid-open
with the hold off. It moves only repos QPC has already cloned (a first clone won't fit
in the 45 s window), pushes the result to the phone feed if that's on, then sleeps.

**Testing it safely:** `MidnightOil --handoff-test to-qpc|to-mac --cwd-prefix <dir>
[--deadline-seconds N] [--idle-wait-seconds N] [--prefs-suite <name>] [--host <user@host>]` runs a move or
return with no UI, restricted to sessions and records inside `<dir>`, and prints JSON. `--prefs-suite` keeps
the run's records, warm-repo list and QPC host in that `UserDefaults` suite instead of the app's own
`com.gokulmc.midnightoil` domain (refused if it names that domain; a flag with no value is an error, never a
silent fallback); `--host` overrides `qpcHost` for the run only, checked by the same `user@host` rule. It refuses `$HOME`, `/`, anything containing
`$HOME`, and anything touching `~/Code`. `swift test` covers the logic;
`MO_LIVE_QPC=1 swift test --filter LiveQPCTests` exercises the real ssh/rsync/git
plumbing against QPC with a throwaway repo and no Claude session.

---

## Testing

```bash
swift test                          # unit tests: pure logic, git recipes, engine against a fake QPC
python3 scripts/qpc/test_mo_remote.py
scripts/e2e.sh [--build] [--with-tailscale-down] [--keep-logs]
```

`scripts/e2e.sh` is the end-to-end regression test for "Compute on QPC". It runs the headless
`--handoff-test` binary from `Midnight Oil.app` (pass `--build` to run `./build.sh` first; it refuses a binary
older than `Sources/` or `scripts/qpc/mo-remote`) against the **real QPC** (`q@qpc` over Tailscale SSH) with
**real interactive `claude` sessions** driven in a pty (`scripts/e2e/ptyclaude.py`: env scrubbed of
`CLAUDE*`/`ANTHROPIC_*`/`AI_AGENT`, trust and MCP prompts answered, permission prompts approved). It prints a
PASS/FAIL table and exits non-zero on any failure. It never uses the GUI and does not touch the running app: it
always passes `--prefs-suite com.gokulmc.midnightoil.e2e` and `--cwd-prefix /Users/gokulmc/mo-e2e`.

| Case | Checks |
|---|---|
| `preflight` | the built bundle carries the repo's helper; the app installs/upgrades it over ssh; `ping` shows the bundled `VERSION`, tmux, `claudeLoggedIn` true (aborts the run with a clear message if not logged in) |
| `move-basic` | a `dirty` repo (modified, deleted, renamed, untracked, ignored `.env.local` and `node_modules/x.js`, session cwd in `src/`), a `clean` repo, a `two` repo with two sessions in one cwd and a non-repo `plain` session: `to-qpc` exits 0, repo sessions' pids are gone, `plain` is alive with the not-a-repo reason, QPC `git status --porcelain` equals the Mac's per repo, `.env.local` arrived and `node_modules` did not, `tmux mo-*` runs with fork ids, Mac HEAD/branches unchanged |
| `context` | in the dirty session's QPC tmux: it answers the codeword it was told on the Mac; then creates `from_qpc.txt`, edits `.env.local` and runs `git commit -am "qpc commit"` |
| `return` | `to-mac`: tmux gone, the commit, `from_qpc.txt` and the `.env.local` edit are on the Mac, the fork transcript is in the Mac's encoded dir, `refs/mo/*` cleaned except the deliberate `-premac`, and `claude --resume <fork> -p` from the Mac answers the codeword |
| `dirty-mac-refusal` | move `clean` again, edit the Mac copy, `to-mac` skips with "Mac changed since handoff", QPC still runs it, the edit is intact; revert and `to-mac` restores it |
| `busy-wait` | a session mid `sleep 20 && echo SLEPT-<n>`: `to-qpc` waits, the transcript has the output and no 137, then it moves and comes back |
| `busy-timeout` | a `sleep 60` with `--idle-wait-seconds 5`: skipped with the busy reason, pid alive, nothing on QPC, the sleep completes |
| `unreachable` | `--host q@qpc-nonexistent`: preflight error, session not stopped, no git remote or `refs/mo` added |
| `unreadable` | an untracked `chmod 000` file: skipped with "couldn't read the repo, so nothing was stopped", pid alive; after `chmod 644` it moves and comes back |
| `kill-mid-handoff` | the headless process is SIGKILLed about 50 ms after the adopt ssh appears (`scripts/e2e/killwatch.py`): the pending record is in the prefs, QPC runs the session, a later `to-mac` restores it and clears the record |
| `tailscale-down` | only with `--with-tailscale-down`: `Tailscale down`, then `to-qpc` must bring it up and succeed. Tailscale is always restored (also on abort). Off by default because it briefly drops the tailnet |
| `cleanup` | after the trap has run: nothing left on either side (below) |

Cases 7 and 8 share one session, so `unreachable` runs before `unreadable`.

**Cost.** About 4 to 5 minutes (the 60 s sleep in `busy-timeout` is the floor). 11 small Claude turns
(`Reply with just OK.`-sized; 12 with `--with-tailscale-down`): 8 typed into local sessions, 2 into the QPC tmux
session, 1 `claude -p`. The summary line prints the count.

**Cleanup** (a trap, also on Ctrl-C and failures, and once before the run in case a previous run crashed):
it signals only pids it started (each re-checked against its command line first), kills the QPC tmux sessions
of this run, removes `~/mo-e2e` and `~/mo/mo-e2e` on QPC, this run's QPC state, staging, log and lock files,
`*mo-e2e*` transcript dirs and `session-env`/`file-history` of its sessions on both sides, the `mo-e2e` project
entries of QPC's `~/.claude.json` (under the helper's own lock), and the prefs suite; then a `cleanup` case in
the table proves it. Logs go to `/tmp/mo-e2e-<uid>/run-*` and are kept only when the run fails (or with
`--keep-logs`). Not removed: lines the sessions added to `~/.claude/history.jsonl`, and the `mo-e2e` trust
entries in the **Mac's** `~/.claude.json` — live Claude sessions rewrite that file constantly, so editing it
risks losing your real settings; the stale entries are harmless.

---

## How it works

```mermaid
stateDiagram-v2
    off : Lid-close: Sleeps
    hold : Holding awake
    park : Parked
    guard : Any guard tripped?

    [*] --> off
    off --> hold : switch on
    hold --> guard : evaluate
    guard --> hold : nothing tripped
    guard --> release : guard tripped ▼

    state release {
        shutdown : lid shut? → sleep the Mac
        stay : lid open? → leave it awake
    }

    release --> park : both outcomes park
    park --> hold : condition clears → re-arms itself
    park --> off : manually switched off
    off --> [*] : mac sleeps (normal)
```


## Guards

The whole point. The hold releases automatically when any of these trip:

| Guard | Default | Rationale |
|---|---|---|
| Battery floor | 25% | macOS's own floor is **1%**, far too late to protect anything |
| Sustained thermal pressure | `serious`+ for 60s | this machine logged a *Dark Wake Thermal Emergency* while closed on AC |
| CPU die temperature | reported, not a guard | real degrees via IOHID sensors — `powermetrics` needs root and has no `smc` sampler on Apple Silicon |
| No network | release 5 min, sleep 30 min | an unreachable Mac has nothing to stay awake for |
| No live Claude sessions | 15 min | nothing worth burning battery for |
| Require power adapter | off | opt-in strictness for the bag case |
| Auto-off timer | never | belt and braces |

Guards that trip on a *condition* re-arm themselves when it clears — the menu
shows "Paused — waiting for…" meanwhile. The auto-off timer and a manual
switch-off do not: those have no condition to clear, and an explicit "off" should
stay off.

The thermal guard requires **60 seconds of sustained** pressure, so a spike during
a compile doesn't drop the hold mid-task.

---

## Two findings that shaped the design

**1. Clearing the flag does not sleep a closed-lid Mac.**

Clamshell sleep is evaluated at the lid-close *event*. Clearing `SleepDisabled`
while the lid is already shut only re-arms it for the *next* close. Measured: the
flag was cleared at 08:42:42 and the Mac was still awake, lid shut, at 08:50 —
over eight minutes later, on battery.

This made every guard decorative as originally written: hit the battery floor in a
bag, "release", and keep draining to zero. Hence `SleepHold.forceSleepNow()`,
which actively sleeps the machine — but **only when the lid is closed**, so a
guard tripping at your desk never sleeps a Mac you're looking at.

Verified: guard fired at 14:44:03 with the lid shut, machine asleep by 14:44:10.

**2. Battery percentage is a re-estimating gauge, not a clock.**

Observed 62% → 61% take 2.5 minutes, then 61% → 60% take **16 seconds**. Never use
battery percentage to time anything.

Lid-closed drain measured between **0.27 and 0.57 %/min** depending on session
load — roughly 3–6 hours from full. Treat it as a range, not a number.

---

## Network resilience

An awake Mac with no network is **worse** than a sleeping one: a Claude session
offline for more than ~10 minutes exits anyway, so the hold burns battery to keep
something unreachable alive. The policy is two-stage:

| Offline for | Action |
|---|---|
| 45s | hotspot rejoin attempts begin, backoff capped at 5 min |
| on "not broadcasting" | **cycle the Wi-Fi radio** so macOS re-runs its own auto-join |
| 5 min | hold released — Mac does **not** sleep; processes keep running |
| 30 min | Mac slept (lid must be shut) |

Stage one never sleeps the machine, so a blip can't. Stage two exists because
releasing the hold doesn't sleep a lid-shut Mac — without it a bagged laptop would
sit awake draining after stage one.

Stage two only fires when the app is parked on `.networkLost`, so it can **only
sleep a Mac this app kept awake**. If you never enabled the hold, macOS is in
charge and the app doesn't intervene.

### It cannot switch your iPhone's hotspot on

`scanForNetworks` only finds networks that are **transmitting**. An idle Personal
Hotspot broadcasts no beacon — it's reachable only over Bluetooth via Instant
Hotspot, which has no public API. Retrying the scan can never work.

So the app escalates instead: macOS re-runs its own auto-join, *including* the
Instant Hotspot trigger, when the Wi-Fi radio comes up. The app cycles the radio
(at most every 5 minutes, only while already offline, no admin rights needed) and
lets macOS do the part it can't.

For this to help, enable **System Settings ▸ Wi-Fi ▸ Auto-Join Hotspot:
Automatically**.

### Detection never uses SSID, deliberately

With the Mac demonstrably online through an iPhone hotspot, both
`networksetup -getairportnetwork` and `system_profiler` reported *no network* —
macOS 14+ gates SSID reads behind Location Services. Anything keyed off SSID would
have declared a false outage. `NWPathMonitor` has no such gate and needs no
permission.

---

## Crash safety

`SleepDisabled` is system-wide and outlives the app, so a force-quit while holding
would leave a Mac that never sleeps. A `LaunchAgent` clears the flag at every
login, so any orphaned hold self-heals.

Verified: `kill -9` left the flag set; the LaunchAgent cleared it.

---

## Architecture

```
Core/
  SleepHold.swift      the only code that touches SleepDisabled; forces sleep
  GuardEngine.swift    policy — when to let go, and when to re-arm
  HotspotJoiner.swift  CoreWLAN rejoin + Keychain password + radio nudge
  ChromeLauncher.swift opens Chrome in the Primary profile; native-host liveness
  Contracts.swift      shared types; the monitors implement these protocols
  Preferences.swift    UserDefaults, with each default's reasoning documented
  Handoff.swift        move-to-QPC models + pure logic: naming, grouping, skip reasons
  GitRecipes.swift     snapshot / push / return recipes, ignored-file filter, child env
  QPCRemote.swift      Tailscale preflight, ssh to mo-remote, helper install, rsync
  HandoffEngine.swift  orchestration: Mac -> QPC and back
  HandoffSummary.swift wording of the result alerts
  HandoffTestMode.swift --handoff-test headless runner, its safety guard, --prefs-suite / --host
Monitors/
  PowerMonitor.swift            IOKit power sources
  ThermalMonitor.swift          thermalState with a 60s dwell
  NetworkMonitor.swift          NWPathMonitor
  ClaudeSessionsWatcher.swift   ~/.claude/sessions/*.json, kill(pid,0) liveness
UI/
  MenuBuilder.swift    stock NSMenu, SF Symbol icons
  AppDelegate.swift    wiring, notifications, login item
  ComputeController.swift  Compute rows: move / bring back / open / battery hook
scripts/qpc/
  mo-remote            the QPC-side helper (python3, JSON in/out), installed over ssh
  test_mo_remote.py    stdlib tests for it: python3 scripts/qpc/test_mo_remote.py
scripts/e2e.sh         end-to-end regression against the real QPC (see Testing); helpers in scripts/e2e/
Tests/MidnightOilTests/  swift test: pure logic, git recipes end to end, engine with a fake QPC
```

`SleepHold` is the mechanism and `GuardEngine` is the policy — kept apart so the
one privileged operation has a single owner.

---

## Verified vs not

**Observed firing on real hardware:** the hold with the lid physically shut,
force-sleep on guard release, the battery-floor guard (including one unprompted
real-world trip at 19%), the adapter guard, the network guard's full cycle
(76s grace → release → re-arm 5s after connectivity returned), crash safety,
sudoers scoping, session liveness filtering, and Open Chrome for Claude with
Chrome already running (host up, another profile's window open) — claude.ai
opened in the Primary profile, and a Claude Code session then drove that browser
through the extension (new tab, navigate, read page text).

**Not yet observed:** the thermal dwell tripping, Launch at Login across a real
login, flag persistence across a reboot, the 30-minute prolonged-outage sleep, the
app performing its own radio nudge, and the CoreWLAN rejoin — `associate()` has
never executed, and Open Chrome for Claude from a fully quit Chrome or from
windowless background mode, plus its two failure alerts.

**Compute on QPC, observed:** the helper install/update, `ping`, the Claude-login
refusal, `prepare`, `git push` and `rsync` to a path containing a space, the detached
`systemd-run` adopt with tmux surviving the unit, `/exit` via tmux, the retire snapshot
and the return trip, all against the real QPC with a throwaway repo and a stand-in for
`claude`; and the snapshot/apply/return recipes in `swift test`.

**Busy sessions, observed (headless, real `claude` 2.1.319 in a pty, throwaway repos under
`~/mo-test`):** a session was asked to run `sleep 25 && echo SLEPT25`; the Bash tool ran it as a
background task, so `status` went `busy` → `shell` (for the 25 s) → `busy` (writing its reply) →
`idle`. `to-qpc` started while the sleep ran, printed "Waiting for 1 busy session(s)…", only
started stopping the session after `idle`, and the transcript's tool result reads `SLEPT25
[exited with code 0]`. The session then ran in tmux on QPC with a fork id, and `to-mac` brought it
back. With `--idle-wait-seconds 5` and a 60 s sleep the move was skipped with the busy reason,
the claude process was never signalled (no `refs/mo`, nothing on QPC), and the sleep finished
with `SLEPT60`. Not observed live: `waiting` (the test Claude ran in auto mode and never asked
for permission; covered by unit tests only).

**Unreadable repo, observed (headless, real `claude` 2.1.319 in a pty, throwaway repo under `~/mo-test`):**
an untracked file was made unreadable (`chmod 000`) so `git add` fails, and the idle session was moved.
The pre-stop snapshot failed, the repo was skipped with "couldn't read the repo, so nothing was
stopped: git add: error: open("secret.txt"): Permission denied", and the claude pid was still alive
and idle (no `refs/mo`). After `chmod 644` the same command moved it (the log shows "Checking…"
before "Stopping…"), and `to-mac` brought it back. The Google Drive case itself (an online-only file
that times out) is covered by unit tests with a failing/injected snapshot and stat; a read-only
`lstat` survey of a real Drive repo found its online-only files without downloading any.

**Compute on QPC, not yet observed:** a real Claude session resumed on QPC (QPC wasn't
logged in when this was built), so `--resume --fork-session --remote-control`, the
phone seeing `qpc · …`, and the fork transcript resuming from VS Code's history are
untested; a move or return of real sessions through the menu (headless `--handoff-test` has now run); the confirm and summary alerts; Open QPC session in
Terminal (macOS Automation prompt); the battery-floor hook firing for real, including
the ntfy line and the 45 s window; first clone of a GitHub repo through `gh` on QPC;
submodules and LFS repos on QPC; a *power-loss* "Mac dies mid-handoff" (the process-kill case is
observed, below).

**Mac dies after adopt, observed:** with a real Claude session started in a pty, the headless
`to-qpc` was SIGKILLed 0.05 s after the adopt ssh was issued. The pending record was in the app
prefs and QPC was running the session; `to-mac` reconciled (cleared pending) and brought it back.
Run again with the prefs record deleted, `to-mac` rebuilt it from QPC's state file (reconcile) and
brought it back. A pending record for a session QPC never heard of was dropped. Not observed: a real
power loss (the prefs write could be lost; reconcile covers that case), and the launch-time
reconcile in the running app.

The distinction is kept deliberately. The force-sleep defect above existed
*precisely because* that code had never run, and nothing here is claimed to work
on the strength of having been written.

---

## Licence

MIT.
