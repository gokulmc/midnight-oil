import Foundation

/// UserDefaults-backed settings. Defaults chosen from the Phase 0 measurements:
/// lid-closed drain was 0.27 %/min (~6h from full), so a 25% floor still leaves
/// roughly 90 minutes of runway after the guard fires.
final class Preferences {
    static let shared = Preferences()
    private let d = UserDefaults.standard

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
    }

    private init() {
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
            Key.ntfyIntervalMinutes: 15,
        ])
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
}
