# Midnight Oil

A macOS menu bar app that keeps a MacBook awake with the lid closed, so Claude
Code Remote Control sessions stay reachable from your phone — with guards so a
laptop in a bag can't quietly drain itself to zero.

Menu bar only (`LSUIElement`), stock `NSMenu`, no Dock icon.

## Why the flag, and not a caffeinate-style assertion

`caffeinate` and IOKit power assertions **cannot** defeat clamshell sleep. When
the lid closes without external power + display + input, macOS sleeps
regardless of any assertion held by a userspace process. The only thing that
holds is the kernel flag:

```
sudo pmset -a disablesleep 1
```

That is system-wide, needs root, and survives the app that set it — which
drives most of the design below.

## Install

```bash
./build.sh                    # builds + signs "Midnight Oil.app"
sudo scripts/install-sudoers.sh
open "Midnight Oil.app"
```

`install-sudoers.sh` grants passwordless sudo for **exactly three literal
commands**, no wildcards:

```
/usr/bin/pmset -a disablesleep 1
/usr/bin/pmset -a disablesleep 0
/usr/bin/pmset sleepnow
```

It validates with `visudo -cf` before installing — a malformed sudoers file can
lock you out of sudo entirely. It also refuses to run if `/etc/sudoers` has no
`includedir` directive, since the drop-in would be silently ignored.

Verified narrow: `sudo -n pmset -a disablesleep 2` is refused.

## Guards

The hold is released automatically when any of these trip:

| Guard | Default |
|---|---|
| Battery floor | 25% |
| Sustained thermal pressure | `serious`+ for 60s |
| Require power adapter | off |
| Auto-off timer | never |
| No live Claude sessions | after 15 min |
| No network | releases at 5 min, sleeps at 30 min |

Guards that trip because a condition changed will **re-arm themselves** when it
clears ("parked"). The auto-off timer and a manual toggle-off do not — they
have no condition to clear.

## Two findings that shaped the design

**1. Clearing the flag does not put a closed-lid Mac to sleep.**
Clamshell sleep is evaluated at the lid-close *event*. Clearing `SleepDisabled`
while the lid is already shut only re-arms it for the *next* close. Measured:
the flag was cleared at 08:42:42 and the Mac was still awake, lid shut, at
08:50 — over 8 minutes later, on battery.

This made the guards decorative as originally written: hit the battery floor in
a bag, "release", and keep draining to zero. Hence `SleepHold.forceSleepNow()`,
which actively sleeps the machine — but only when the lid is closed, so a guard
firing at your desk doesn't sleep a Mac you're looking at.

Verified: guard fired at 14:44:03 with the lid shut, machine asleep by 14:44:10.

**2. Battery percentage is a re-estimating gauge, not a clock.**
Observed 62% → 61% take 2.5 minutes, then 61% → 60% take **16 seconds**. Don't
use battery percentage to time anything.

Lid-closed drain measured between **0.27 and 0.57 %/min** depending on session
load — roughly 3–6 hours from full. Treat it as a range.

## Network resilience, and what it cannot do

An awake Mac with no network is **worse** than a sleeping one: a Claude session
offline for more than ~10 minutes exits anyway, so the hold would be burning
battery to keep something unreachable alive. Hence the network guard — it releases
after 5 minutes offline and re-arms when connectivity returns.

If you set a hotspot (menu ▸ *Set hotspot…*), the app will try to rejoin it 45
seconds into an outage, with exponential backoff from 30s up to 10 minutes. The
SSID goes in `UserDefaults`; the password goes in the Keychain
(`kSecAttrAccessibleAfterFirstUnlock`, so it works with the screen locked).

### Why retrying the scan alone can't work — and what does

`scanForNetworks` only finds networks that are **transmitting**. An idle Personal
Hotspot broadcasts no beacon, so it is not on the air to be found; it is visible
only over Bluetooth, via Instant Hotspot. Retrying the scan a thousand times finds
nothing.

The app therefore escalates. macOS re-runs its own auto-join — including the
Instant Hotspot trigger — when the Wi-Fi radio comes up, so during an outage the
app cycles the radio (at most every 5 minutes, and only while already offline, so
there is no working connection to lose). Wi-Fi power needs no admin rights.

Evidence this works, measured 2026-08-10: on all three occasions the radio was
powered back on while offline, the Mac landed on `172.20.10.3` — the iPhone
hotspot — within ~5 seconds.

Disable it with menu ▸ *Cycle Wi-Fi to find hotspot*.

**It cannot switch your iPhone's hotspot on directly.** `CWInterface.associate` can only
join a network that is already broadcasting. Waking a hotspot that is off is
Instant Hotspot, which macOS drives over Bluetooth through private frameworks with
no public API. The supported way to get that behaviour is:

> System Settings ▸ Wi-Fi ▸ **Auto-Join Hotspot: Automatically**

Turn that on. It covers the case this app structurally cannot, and the two compose
fine — macOS wakes the hotspot, this app notices connectivity returned and re-arms.

**Detection never uses SSID, deliberately.** Measured 2026-08-10: with the Mac
demonstrably online via an iPhone hotspot (`en0 = 172.20.10.3`), both
`networksetup -getairportnetwork` and `system_profiler` reported no or redacted
network, because macOS 14+ gates SSID reads behind Location Services. Anything
keyed off SSID would have declared an outage. `NWPathMonitor` has no such gate and
needs no permission. Location is requested only if you configure a hotspot, since
scanning does require it.

## Crash safety

`SleepDisabled` is system-wide and outlives the app, so a force-quit while
holding would leave a Mac that never sleeps. `LaunchAgents/com.gokulmc.midnightoil.reset.plist`
clears the flag at every login.

Verified: `kill -9` left the flag set; the LaunchAgent cleared it.

## Uninstall

```bash
sudo scripts/uninstall.sh
```

Clears the flag first, then removes the sudoers rule and the LaunchAgent.

## Verified vs not

Observed working: hold with the lid physically shut (via the app), force-sleep
on guard release, battery-floor guard, adapter guard, guards correctly skipping
force-sleep with the lid open, crash safety, sudoers scoping, session liveness
filtering, notifications.

The battery-floor guard has also fired unprompted in normal use (19% against a 25%
floor), not only under test conditions.

The **network guard** is verified end to end (2026-08-10). With Wi-Fi switched off:

```
15:01:12  hold=1  wifi=Off  ip=none          ← outage detected, hold RETAINED
15:02:28  hold=0  wifi=Off  ip=none          ← released after 76s (60s grace + tick)
15:02:48  hold=1  wifi=On   ip=172.20.10.3   ← re-armed 5s after connectivity returned
```

Retaining the hold for 76 seconds of confirmed outage is the point: an immediate
release would let every transient blip sleep the machine. 53 continuous samples,
no gaps, and no sleep event — force-sleep was correctly skipped because the lid
was open.

### Two-stage network policy

| Offline for | Action |
|---|---|
| 45s | hotspot rejoin attempts begin (backoff capped at 5 min) |
| 5 min (`networkGraceMinutes`) | hold released — **Mac does not sleep** |
| 30 min (`networkSleepMinutes`) | Mac slept, lid must be shut |

Stage one never sleeps the machine, so a blip cannot. But releasing the hold does
not sleep a lid-shut Mac, so without stage two a bagged laptop would sit awake
draining indefinitely after stage one. The 30-minute gap gives a running process
time to finish and the hotspot time to reappear.

Stage two only fires when the app is parked on `.networkLost`, so it can **only
sleep a Mac this app kept awake** — if you never enabled the hold, macOS is in
charge and the app does not intervene. It refuses with the lid open, and latches
only on success, so closing the lid later during the same outage still sleeps it.

**Stage one never force-sleeps, by choice.** Every other guard actively sleeps
the Mac when it trips with the lid shut; `.networkLost` only clears the flag, so a
network blip can never put the machine to sleep. The trade-off is explicit: since
clearing the flag does not sleep a lid-shut Mac, losing the network no longer saves
battery in a bag — the **battery floor guard is the backstop** there, and it does
force sleep (observed: fired 14:44:03, asleep by 14:44:10).

**Not yet observed:** the thermal dwell tripping (needs sustained `serious`
pressure, hard to provoke on Apple Silicon), Launch at Login across a real login,
flag persistence across a reboot, and the hotspot rejoin path — `CWInterface.associate` has still never executed,
since powering the radio off makes scanning impossible. Whether it needs admin
rights for a first-time join is therefore also unknown. Treat all of these as
untested: the force-sleep defect existed precisely because that code had never run.

## Regenerating the icon

```bash
swift Tools/make-icon.swift
iconutil -c icns AppIcon.iconset
```
