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
Monitors/
  PowerMonitor.swift            IOKit power sources
  ThermalMonitor.swift          thermalState with a 60s dwell
  NetworkMonitor.swift          NWPathMonitor
  ClaudeSessionsWatcher.swift   ~/.claude/sessions/*.json, kill(pid,0) liveness
UI/
  MenuBuilder.swift    stock NSMenu, SF Symbol icons
  AppDelegate.swift    wiring, notifications, login item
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

The distinction is kept deliberately. The force-sleep defect above existed
*precisely because* that code had never run, and nothing here is claimed to work
on the strength of having been written.

---

## Licence

MIT.
