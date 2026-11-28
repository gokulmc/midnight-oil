import Foundation

/// UserDefaults-backed settings. Defaults chosen from the Phase 0 measurements:
/// lid-closed drain was 0.27 %/min (~6h from full), so a 25% floor still leaves
/// roughly 90 minutes of runway after the guard fires.
final class Preferences {
    static let shared = Preferences()
    private let d: UserDefaults

    private enum Key {
        static let batteryFloor = "batteryFloor"
        static let requireAdapter = "requireAdapter"
        static let autoOffMinutes = "autoOffMinutes"     // 0 == never
        static let releaseWhenClaudeIdle = "releaseWhenClaudeIdle"
        static let claudeIdleMinutes = "claudeIdleMinutes"
        static let releaseWhenOffline = "releaseWhenOffline"
        static let networkGraceMinutes = "networkGraceMinutes"
        static let autoJoinHotspot = "autoJoinHotspot"
        static let hotspotSSID = "hotspotSSID"
        static let networkSleepMinutes = "networkSleepMinutes"
        static let nudgeWiFiRadio = "nudgeWiFiRadio"
        static let ntfyEnabled = "ntfyEnabled"
        static let ntfyTopic = "ntfyTopic"
        static let ntfyIntervalMinutes = "ntfyIntervalMinutes"
        static let qpcSessions = "qpcSessions"
        static let warmRepos = "warmRepos"
        static let handoffBeforeBatterySleep = "handoffBeforeBatterySleep"
        static let qpcHost = "qpcHost"
        static let computeEnabled = "computeEnabled"
        static let computeMigrationDone = "computeMigrationDone"
        static let sleepSetupPromptedVersion = "sleepSetupPromptedVersion"
    }

    /// `defaults` is injectable so the headless test mode (`--prefs-suite`) and unit tests can use a
    /// private suite instead of the app's own domain.
    init(defaults: UserDefaults = .standard) {
        d = defaults
        d.register(defaults: [
            Key.batteryFloor: 25,
            Key.requireAdapter: false,
            Key.autoOffMinutes: 0,
            Key.releaseWhenClaudeIdle: true,
            Key.claudeIdleMinutes: 15,
            Key.releaseWhenOffline: true,
            // 5 min sits under the ~10 min offline window after which a Claude
            // session exits anyway — past that, staying awake achieves nothing
            // and only burns battery.
            Key.networkGraceMinutes: 5,
            Key.autoJoinHotspot: true,
            // Stage two. Long enough that a running process can finish and the
            // hotspot can come back on its own; short enough that a bagged Mac
            // isn't draining all afternoon for nothing. 0 disables it.
            Key.networkSleepMinutes: 30,
            Key.nudgeWiFiRadio: true,
            Key.ntfyEnabled: false,
            Key.ntfyIntervalMinutes: 30,
            Key.handoffBeforeBatterySleep: false,
            // computeEnabled and qpcHost are deliberately NOT registered: "off" and "empty" are
            // their defaults (see the getters), but migrateComputeIfNeeded() must be able to tell
            // "the user never set this" from "the user set it", and a registered default hides that.
        ])
    }

    /// One-time upgrade step for people who used "Compute on QPC" before it became opt-in
    /// ("Remote Compute"). If they never touched the new switch and their defaults show they were
    /// using it (sessions on the remote, warm repos, the battery hand-off, or a stored host), it
    /// is switched on and, when no host was stored (the old built-in default q@qpc was in use),
    /// that host is stored so nothing changes for them. Everyone else starts with it off.
    func migrateComputeIfNeeded() {
        guard !d.bool(forKey: Key.computeMigrationDone) else { return }
        defer { d.set(true, forKey: Key.computeMigrationDone) }
        guard d.object(forKey: Key.computeEnabled) == nil else { return }
        let storedHost = (d.object(forKey: Key.qpcHost) as? String).map { !$0.isEmpty } ?? false
        let wasUsing = !qpcSessions.isEmpty || !warmRepos.isEmpty || handoffBeforeBatterySleep || storedHost
        guard wasUsing else { return }
        computeEnabled = true
        if !storedHost { qpcHost = "q@qpc" }
    }

    /// Remote Compute (moving sessions to an always-on machine). Off until the user turns it on.
    var computeEnabled: Bool {
        get { d.bool(forKey: Key.computeEnabled) }
        set { d.set(newValue, forKey: Key.computeEnabled) }
    }

    /// The app version for which the first-launch "allow sleep control" prompt was already shown.
    var sleepSetupPromptedVersion: String? {
        get { d.string(forKey: Key.sleepSetupPromptedVersion) }
        set { d.set(newValue, forKey: Key.sleepSetupPromptedVersion) }
    }

    var batteryFloor: Int {
        get { d.integer(forKey: Key.batteryFloor) }
        set { d.set(newValue, forKey: Key.batteryFloor) }
    }

    var requireAdapter: Bool {
        get { d.bool(forKey: Key.requireAdapter) }
        set { d.set(newValue, forKey: Key.requireAdapter) }
    }

    /// 0 means no timer.
    var autoOffMinutes: Int {
        get { d.integer(forKey: Key.autoOffMinutes) }
        set { d.set(newValue, forKey: Key.autoOffMinutes) }
    }

    var releaseWhenClaudeIdle: Bool {
        get { d.bool(forKey: Key.releaseWhenClaudeIdle) }
        set { d.set(newValue, forKey: Key.releaseWhenClaudeIdle) }
    }

    var claudeIdleMinutes: Int {
        get { d.integer(forKey: Key.claudeIdleMinutes) }
        set { d.set(newValue, forKey: Key.claudeIdleMinutes) }
    }

    var releaseWhenOffline: Bool {
        get { d.bool(forKey: Key.releaseWhenOffline) }
        set { d.set(newValue, forKey: Key.releaseWhenOffline) }
    }

    var networkGraceMinutes: Int {
        get { d.integer(forKey: Key.networkGraceMinutes) }
        set { d.set(newValue, forKey: Key.networkGraceMinutes) }
    }

    var autoJoinHotspot: Bool {
        get { d.bool(forKey: Key.autoJoinHotspot) }
        set { d.set(newValue, forKey: Key.autoJoinHotspot) }
    }

    var networkSleepMinutes: Int {
        get { d.integer(forKey: Key.networkSleepMinutes) }
        set { d.set(newValue, forKey: Key.networkSleepMinutes) }
    }

    /// Cycle the Wi-Fi radio during an outage so macOS re-runs its own auto-join,
    /// which is the only thing that can wake an idle Personal Hotspot.
    var nudgeWiFiRadio: Bool {
        get { d.bool(forKey: Key.nudgeWiFiRadio) }
        set { d.set(newValue, forKey: Key.nudgeWiFiRadio) }
    }

    /// Push Mac status to an ntfy topic so the phone can read it.
    var ntfyEnabled: Bool {
        get { d.bool(forKey: Key.ntfyEnabled) }
        set { d.set(newValue, forKey: Key.ntfyEnabled) }
    }

    /// The topic name is the only auth ntfy.sh provides — generated, never chosen.
    var ntfyTopic: String? {
        get { d.string(forKey: Key.ntfyTopic) }
        set { d.set(newValue, forKey: Key.ntfyTopic) }
    }

    var ntfyIntervalMinutes: Int {
        get { d.integer(forKey: Key.ntfyIntervalMinutes) }
        set { d.set(newValue, forKey: Key.ntfyIntervalMinutes) }
    }

    /// Password lives in the Keychain (HotspotJoiner), never here.
    var hotspotSSID: String? {
        get { d.string(forKey: Key.hotspotSSID) }
        set { d.set(newValue, forKey: Key.hotspotSSID) }
    }

    /// Sessions that currently live on QPC, by session id (JSON-encoded). Written only
    /// on the main thread so the menu and the handoff never race over it.
    var qpcSessions: [String: QPCSessionRecord] {
        get { Handoff.loadRecords(d.data(forKey: Key.qpcSessions)) }
        set {
            d.set(Handoff.saveRecords(newValue), forKey: Key.qpcSessions)
            // The pending record must be on disk before the adopt ssh goes out: the whole point
            // is to survive the process being killed right after.
            d.synchronize()
        }
    }

    /// Repo paths (relative to home) QPC has already cloned — the only ones the
    /// battery-floor handoff may move, because a first clone won't fit in its window.
    var warmRepos: [String] {
        get { d.stringArray(forKey: Key.warmRepos) ?? [] }
        set { d.set(newValue, forKey: Key.warmRepos) }
    }

    /// Opt-in: when the battery floor trips, move warm-repo sessions to the remote machine before sleeping.
    var handoffBeforeBatterySleep: Bool {
        get { d.bool(forKey: Key.handoffBeforeBatterySleep) }
        set { d.set(newValue, forKey: Key.handoffBeforeBatterySleep) }
    }

    /// `user@host` of the always-on machine (key-less ssh, e.g. Tailscale SSH); empty until
    /// Remote Compute is set up. Validated on entry.
    var qpcHost: String {
        get { d.string(forKey: Key.qpcHost) ?? "" }
        set { d.set(newValue, forKey: Key.qpcHost) }
    }
}
