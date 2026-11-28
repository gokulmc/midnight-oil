// Shared types and protocols. Frozen interface — the monitors implement these,
// GuardEngine consumes them, and the UI only ever reads GuardEngine.State.

import Foundation

// MARK: - Power

enum PowerSource: String {
    case ac = "AC"
    case battery = "Battery"
    case unknown = "?"
}

struct PowerState: Equatable {
    var percent: Int          // 0...100, -1 if unknown
    var source: PowerSource
    var isCharging: Bool

    static let unknown = PowerState(percent: -1, source: .unknown, isCharging: false)

    var onAC: Bool { source == .ac }
    /// Treat unknown (-1) as safe so a failed read never triggers a spurious release.
    func isBelow(_ floor: Int) -> Bool { percent >= 0 && percent < floor }
}

protocol PowerMonitoring: AnyObject {
    var state: PowerState { get }
    /// Called on the main thread whenever battery %, source, or charging changes.
    var onChange: ((PowerState) -> Void)? { get set }
    func start()
    func stop()
}

// MARK: - Thermal

enum ThermalLevel: Int, Comparable {
    case nominal = 0, fair = 1, serious = 2, critical = 3

    var label: String {
        switch self {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        }
    }

    static func < (a: ThermalLevel, b: ThermalLevel) -> Bool { a.rawValue < b.rawValue }
}

protocol ThermalMonitoring: AnyObject {
    /// The instantaneous reading.
    var level: ThermalLevel { get }
    /// True only once the level has been at .serious or worse continuously for the
    /// dwell period — this is what GuardEngine acts on, so a momentary spike during
    /// a build doesn't drop the hold.
    var isSustainedHot: Bool { get }
    var onChange: ((ThermalLevel, Bool) -> Void)? { get set }
    func start()
    func stop()
}

// MARK: - Claude sessions

struct ClaudeSession: Equatable, Identifiable {
    var id: String { sessionId }
    let pid: pid_t
    let sessionId: String
    let cwd: String
    let name: String
    let kind: String
    let entrypoint: String

    /// "~/project" rather than the absolute path, for the menu.
    var displayPath: String {
        let home = NSHomeDirectory()
        return cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd
    }
}

protocol ClaudeSessionsWatching: AnyObject {
    var sessions: [ClaudeSession] { get }
    var onChange: (([ClaudeSession]) -> Void)? { get set }
    func start()
    func stop()
    func refresh()
}

// MARK: - Network

struct NetworkState: Equatable {
    var isOnline: Bool
    var isExpensive: Bool      // cellular or hotspot-backed
    var interface: String      // "Wi-Fi", "Wired", "Cellular", "—"

    /// Defaults to online: a monitor that hasn't reported yet must never look like
    /// an outage, or the guard would trip on every launch.
    static let unknown = NetworkState(isOnline: true, isExpensive: false, interface: "…")
}

protocol NetworkMonitoring: AnyObject {
    var state: NetworkState { get }
    var onChange: ((NetworkState) -> Void)? { get set }
    func start()
    func stop()
}

// MARK: - The privileged mechanism

/// Why the hold ended. Determines whether we merely re-arm sleep or actively
/// force it — see GuardEngine.release(_:).
enum ReleaseReason: Equatable {
    case userToggle
    case batteryFloor(Int)
    case thermal
    case timerExpired
    case adapterUnplugged
    case claudeIdle
    case networkLost
    case appQuitting

    /// Guard-initiated releases happen when nobody is looking at the machine, so
    /// they must actually put it to sleep. A user flipping the switch at their
    /// desk must not have their Mac sleep out from under them.
    ///
    /// .networkLost is deliberately excluded: a network blip must never be able to
    /// sleep the machine. The trade-off is explicit — because clearing the flag
    /// does NOT sleep a lid-shut Mac (measured: still awake 8+ min after a
    /// release), losing the network no longer saves battery in a bag. The battery
    /// floor guard is the backstop for that case, and it does force sleep.
    var shouldForceSleep: Bool {
        switch self {
        case .userToggle, .appQuitting, .networkLost: return false
        case .batteryFloor, .thermal, .timerExpired, .adapterUnplugged, .claudeIdle: return true
        }
    }

    var userFacingText: String {
        switch self {
        case .userToggle:        return "Turned off"
        case .batteryFloor(let p): return "Sleep restored — battery fell to \(p)%"
        case .thermal:           return "Sleep restored — the Mac was running hot"
        case .timerExpired:      return "Sleep restored — timer elapsed"
        case .adapterUnplugged:  return "Sleep restored — power adapter unplugged"
        case .claudeIdle:        return "Sleep restored — no Claude sessions left"
        case .networkLost:       return "Hold released — no network could reach this Mac. It will sleep at the next lid close."
        case .appQuitting:       return "Sleep restored — Midnight Oil quit"
        }
    }

    /// Whether the hold should re-arm itself once the tripping condition clears.
    /// The timer is deliberately excluded: "off after 1 hour" has no condition to
    /// clear, so resuming it would defeat the setting entirely. A manual toggle
    /// off means the user wants it off, full stop.
    var canAutoResume: Bool {
        switch self {
        case .batteryFloor, .thermal, .adapterUnplugged, .claudeIdle, .networkLost: return true
        case .timerExpired, .userToggle, .appQuitting: return false
        }
    }

    /// Shown in the menu header while the hold is parked waiting on this.
    var waitingText: String {
        switch self {
        case .batteryFloor(let p): return "Paused — waiting for charge above \(p)%"
        case .thermal:           return "Paused — waiting for the Mac to cool"
        case .adapterUnplugged:  return "Paused — waiting for power"
        case .claudeIdle:        return "Paused — waiting for a Claude session"
        case .networkLost:       return "Paused — waiting for a network"
        case .timerExpired, .userToggle, .appQuitting: return "Lid-close: Sleeps"
        }
    }

    var resumeText: String {
        switch self {
        case .batteryFloor:      return "Holding again — battery recovered"
        case .thermal:           return "Holding again — the Mac cooled down"
        case .adapterUnplugged:  return "Holding again — back on power"
        case .claudeIdle:        return "Holding again — Claude session started"
        case .networkLost:       return "Holding again — back online"
        case .timerExpired, .userToggle, .appQuitting: return "Holding again"
        }
    }
}

enum HoldError: LocalizedError {
    case notAuthorized
    case commandFailed(Int32, String)

    var errorDescription: String? {
        switch self {
        case .notAuthorized:
            return "Midnight Oil can't change the sleep setting yet. Choose “Set Up Sleep Permission…” in the menu to allow it."
        case .commandFailed(let code, let output):
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return "pmset failed (exit \(code))\(trimmed.isEmpty ? "" : ": \(trimmed)")"
        }
    }
}
