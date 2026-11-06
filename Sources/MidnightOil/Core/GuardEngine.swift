// Policy. SleepHold is the mechanism; this decides when to let go.
//
// Every guard here exists because a Phase 0 measurement said it had to:
//   battery  — lid-closed drain measured at 0.27 %/min, and macOS's own floor is
//              1% (log, 2026-08-08 15:18), far too late to protect anything.
//   thermal  — this machine already logged a 'Dark Wake Thermal Emergency' while
//              closed on AC (log, 2026-08-09 00:36:26).
//   adapter  — opt-in strictness for the bag case.
//   network  — an awake Mac with no network is strictly worse than a sleeping one:
//              a Claude session offline >10 min exits anyway, so the hold would be
//              burning battery to keep something unreachable alive.

import Foundation

final class GuardEngine {
    struct State {
        var isHolding = false
        var heldSince: Date?
        var power: PowerState = .unknown
        var thermal: ThermalLevel = .nominal
        var cpuCelsius: Double?
        var sessions: [ClaudeSession] = []
        var network: NetworkState = .unknown
        var authorized = true
        var lastRelease: ReleaseReason?
        /// Non-nil while the hold is parked waiting for a condition to clear.
        var parked: ReleaseReason?
        var lastError: String?

        var heldDuration: TimeInterval? {
            heldSince.map { Date().timeIntervalSince($0) }
        }
    }

    private(set) var state = State()

    private let hold: SleepHold
    private let power: PowerMonitoring
    private let thermal: ThermalMonitoring
    private let claude: ClaudeSessionsWatching
    private let network: NetworkMonitoring
    private let hotspot: HotspotJoiner
    private let temperature = TemperatureReader()
    private let prefs = Preferences.shared

    /// Transient drops are routine; don't thrash the radio or the hold on them.
    private static let joinGrace: TimeInterval = 45

    private var tick: Timer?
    private var sessionsEmptySince: Date?
    private var offlineSince: Date?
    /// One forced sleep per outage — not once per tick.
    private var forcedSleepThisOutage = false
    /// Set when a guard let go. While non-nil the hold is "parked": it re-arms by
    /// itself once nothing is tripped. Cleared by an explicit user toggle, so
    /// turning it off by hand stays off.
    private var suspendedBy: ReleaseReason?
    /// Non-nil while a hook-delayed sleep is pending; the token makes it fire once.
    private var pendingSleep: UUID?

    /// Main-thread callback whenever anything the menu displays changes.
    var onStateChange: ((State) -> Void)?
    /// Guard-initiated release, for the notification.
    var onGuardRelease: ((ReleaseReason) -> Void)?
    /// The hold re-armed itself after the tripping condition cleared.
    var onGuardResume: ((ReleaseReason) -> Void)?
    /// Stage two: slept the Mac after a prolonged outage.
    var onProlongedOutageSleep: ((Int) -> Void)?
    /// Battery-floor only: runs after the flag is cleared but before the Mac is
    /// slept, so work (e.g. a remote handoff) can finish first. Call `done` — from
    /// any thread — when finished; sleep happens then, or at `deadline`, whichever
    /// is first. Runs on the main thread, so it must return promptly.
    var beforeForceSleep: ((ReleaseReason, _ deadline: Date, _ done: @escaping () -> Void) -> Void)?
    var forceSleepGrace: TimeInterval = 45

    init(hold: SleepHold,
         power: PowerMonitoring,
         thermal: ThermalMonitoring,
         claude: ClaudeSessionsWatching,
         network: NetworkMonitoring,
         hotspot: HotspotJoiner = HotspotJoiner()) {
        self.hold = hold
        self.power = power
        self.thermal = thermal
        self.claude = claude
        self.network = network
        self.hotspot = hotspot
    }

    func start() {
        power.onChange = { [weak self] in self?.state.power = $0; self?.evaluate() }
        thermal.onChange = { [weak self] level, _ in self?.state.thermal = level; self?.evaluate() }
        claude.onChange = { [weak self] in self?.state.sessions = $0; self?.evaluate() }
        network.onChange = { [weak self] in self?.state.network = $0; self?.evaluate() }

        power.start(); thermal.start(); claude.start(); network.start()

        state.power = power.state
        state.thermal = thermal.level
        state.sessions = claude.sessions
        state.network = network.state
        state.cpuCelsius = temperature.cpuDieCelsius()
        state.isHolding = hold.isHolding
        state.heldSince = hold.heldSince
        state.authorized = SleepHold.isAuthorized()

        // Covers the timer and the Claude-idle dwell, which no callback announces.
        tick = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.state.cpuCelsius = self?.temperature.cpuDieCelsius()
            self?.claude.refresh()
            self?.evaluate()
        }
        evaluate()
    }

    func stop() {
        tick?.invalidate(); tick = nil
        power.stop(); thermal.stop(); claude.stop(); network.stop()
    }

    // MARK: - Intent

    func setHolding(_ on: Bool) {
        do {
            if on {
                guard SleepHold.isAuthorized() else {
                    state.authorized = false
                    state.lastError = HoldError.notAuthorized.errorDescription
                    publish(); return
                }
                try hold.hold()
                sessionsEmptySince = nil
                suspendedBy = nil
            } else {
                try hold.release(reason: .userToggle)
                suspendedBy = nil   // explicit off means off; never auto-resume
            }
            state.lastError = nil
            state.lastRelease = on ? nil : .userToggle
        } catch {
            state.lastError = error.localizedDescription
            if case HoldError.notAuthorized = error { state.authorized = false }
        }
        // Evaluate rather than just publish: switching on while a guard is already
        // tripped (say, on battery with "require adapter" set) must park it now,
        // not leave it wrongly holding until the next 20s tick.
        evaluate()
    }

    func releaseForQuit() {
        try? hold.release(reason: .appQuitting)
    }

    /// Re-check on menu open. Authorization is granted out-of-band by running the
    /// install script, so a value cached at launch goes stale the moment the user
    /// does exactly what the menu told them to.
    func refreshAuthorization() {
        let ok = SleepHold.isAuthorized()
        guard ok != state.authorized else { return }
        state.authorized = ok
        if ok { state.lastError = nil }
        publish()
    }

    // MARK: - Policy

    private func evaluate() {
        syncFromHold()
        updateNetworkTracking()

        if state.isHolding {
            if let reason = firstTrippedGuard() { release(reason) }
        } else if let parked = suspendedBy, parked.canAutoResume {
            // Track the idle dwell even while parked, or a resume would trip
            // straight back out on a stale timestamp.
            if state.sessions.isEmpty { sessionsEmptySince = sessionsEmptySince ?? Date() }
            else { sessionsEmptySince = nil }

            if firstTrippedGuard() == nil { resume(from: parked) }
        } else {
            if state.sessions.isEmpty { sessionsEmptySince = sessionsEmptySince ?? Date() }
            else { sessionsEmptySince = nil }
        }
        publish()
    }

    private func resume(from parked: ReleaseReason) {
        do {
            try hold.hold()
            suspendedBy = nil
            state.lastRelease = nil
            state.lastError = nil
            onGuardResume?(parked)
        } catch {
            state.lastError = error.localizedDescription
        }
        syncFromHold()
    }

    /// Ordered by severity — the most alarming reason is the one worth reporting.
    private func firstTrippedGuard() -> ReleaseReason? {
        if state.power.isBelow(prefs.batteryFloor) {
            return .batteryFloor(state.power.percent)
        }
        if thermal.isSustainedHot {
            return .thermal
        }
        if prefs.requireAdapter && !state.power.onAC && state.power.source != .unknown {
            return .adapterUnplugged
        }
        if prefs.releaseWhenOffline,
           let since = offlineSince,
           Date().timeIntervalSince(since) >= Double(prefs.networkGraceMinutes) * 60 {
            return .networkLost
        }
        if prefs.autoOffMinutes > 0,
           let since = state.heldSince,
           Date().timeIntervalSince(since) >= Double(prefs.autoOffMinutes) * 60 {
            return .timerExpired
        }
        if prefs.releaseWhenClaudeIdle {
            if state.sessions.isEmpty {
                let since = sessionsEmptySince ?? Date()
                sessionsEmptySince = since
                if Date().timeIntervalSince(since) >= Double(prefs.claudeIdleMinutes) * 60 {
                    return .claudeIdle
                }
            } else {
                sessionsEmptySince = nil
            }
        }
        return nil
    }

    /// Kept out of firstTrippedGuard() so that a pure "is anything tripped?" query
    /// — which also runs while parked, to decide whether to resume — never has the
    /// side effect of kicking off a Wi-Fi scan.
    private func updateNetworkTracking() {
        guard !state.network.isOnline else {
            if offlineSince != nil { hotspot.resetBackoff() }
            offlineSince = nil
            forcedSleepThisOutage = false
            return
        }
        offlineSince = offlineSince ?? Date()
        maybeAttemptHotspotJoin()
        maybeSleepForProlongedOutage()
    }

    /// Stage two of the network policy.
    ///
    /// Stage one (.networkLost) deliberately does not force sleep, so a blip can
    /// never sleep the Mac. But releasing the hold does NOT sleep a lid-shut
    /// machine — clamshell sleep is evaluated at the lid-close event — so after
    /// stage one a bagged Mac sits there awake, draining, indefinitely. Once the
    /// network has been gone long enough that a running process has had time to
    /// finish and the hotspot has had time to reappear, there is nothing left to
    /// stay awake for.
    ///
    /// Scoped to suspendedBy == .networkLost on purpose: this must only ever sleep
    /// a Mac that *we* kept awake. If the user never turned the hold on, macOS's
    /// own power management is in charge and we have no business intervening.
    private func maybeSleepForProlongedOutage() {
        guard prefs.releaseWhenOffline,
              prefs.networkSleepMinutes > 0,
              !forcedSleepThisOutage,
              suspendedBy == .networkLost,
              let since = offlineSince else { return }

        let offlineFor = Date().timeIntervalSince(since)
        guard offlineFor >= Double(prefs.networkSleepMinutes) * 60 else { return }

        // Returns false with the lid open — someone is present, so leave it alone.
        // Not latched in that case, so closing the lid later still sleeps it.
        if hold.sleepIfLidClosed() {
            forcedSleepThisOutage = true
            onProlongedOutageSleep?(Int(offlineFor / 60))
        }
    }

    private func maybeAttemptHotspotJoin() {
        guard let since = offlineSince,
              Date().timeIntervalSince(since) >= Self.joinGrace else { return }

        // No SSID configured? The radio nudge still applies — it doesn't need to
        // know a network name, it just asks macOS to look again.
        guard prefs.autoJoinHotspot, let ssid = prefs.hotspotSSID, !ssid.isEmpty else {
            if prefs.nudgeWiFiRadio, hotspot.canCycleRadioNow {
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    self?.hotspot.nudgeRadio()
                }
            }
            return
        }
        guard hotspot.canAttemptNow else { return }

        // join() scans and associates synchronously; never on the main thread.
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            do {
                try self.hotspot.join(ssid: ssid)
            } catch {
                // A scan can only find networks that are transmitting. An idle
                // Personal Hotspot broadcasts nothing, so no number of retries
                // will ever see it — escalate to the radio nudge instead, which
                // makes macOS re-run the auto-join that CAN wake it.
                if case HotspotJoiner.JoinError.notBroadcasting = error,
                   self.prefs.nudgeWiFiRadio,
                   self.hotspot.canCycleRadioNow {
                    self.hotspot.nudgeRadio()
                }
                DispatchQueue.main.async {
                    self.state.lastError = error.localizedDescription
                    self.publish()
                }
            }
        }
    }

    private func release(_ reason: ReleaseReason) {
        do {
            try hold.release(reason: reason)
            state.lastRelease = reason
            state.lastError = nil
            suspendedBy = reason.canAutoResume ? reason : nil
            onGuardRelease?(reason)   // before sleeping, so the notification gets out
            forceSleepIfNeeded(reason)
        } catch {
            state.lastError = error.localizedDescription
        }
        syncFromHold()
    }

    /// Clearing the flag doesn't sleep a lid-shut Mac, so a guard release must.
    /// Only the battery floor may wait for the hook; thermal and the rest never do.
    private func forceSleepIfNeeded(_ reason: ReleaseReason) {
        guard reason.shouldForceSleep else { return }

        guard case .batteryFloor = reason, let hook = beforeForceSleep else {
            pendingSleep = nil   // an immediate sleep supersedes a pending one
            hold.sleepIfLidClosed()
            return
        }
        guard pendingSleep == nil else { return }   // the pending one will sleep

        let token = UUID()
        pendingSleep = token
        let deadline = Date().addingTimeInterval(forceSleepGrace)
        let sleep: () -> Void = { [weak self] in
            guard let self, self.pendingSleep == token else { return }   // already fired
            self.pendingSleep = nil
            // Plugged in meanwhile and auto-resumed: sleeping now would undo that.
            guard !self.hold.isHolding else { return }
            self.hold.sleepIfLidClosed()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + forceSleepGrace, execute: sleep)
        hook(reason, deadline) { DispatchQueue.main.async(execute: sleep) }
    }

    private func syncFromHold() {
        state.isHolding = hold.isHolding
        state.heldSince = hold.heldSince
        state.parked = state.isHolding ? nil : suspendedBy
    }

    private func publish() {
        let s = state
        if Thread.isMainThread { onStateChange?(s) }
        else { DispatchQueue.main.async { [weak self] in self?.onStateChange?(s) } }
    }
}
