// Turns ProcessInfo's thermal state into the durable signal GuardEngine acts on.
//
// thermalStateDidChangeNotification only fires on transitions, so a brief spike
// during a compile (nominal -> serious -> nominal in a few seconds) would never
// reach isSustainedHot if we only reacted to notifications. A periodic timer
// re-checks how long the current hot streak has lasted and flips isSustainedHot
// once it crosses `dwell`. Dropping below .serious resets the streak immediately,
// on the notification, so a cooldown is reported without waiting for the timer.
//
// pmset -g therm returns nothing on this machine (Phase 0) — ProcessInfo.thermalState
// is the only source used here, and needs no privileges.

import Foundation

final class ThermalMonitor: ThermalMonitoring {
    private let dwell: TimeInterval
    private let pollInterval: TimeInterval = 10

    private(set) var level: ThermalLevel = .nominal
    private(set) var isSustainedHot: Bool = false

    var onChange: ((ThermalLevel, Bool) -> Void)?

    private var observer: NSObjectProtocol?
    private var timer: Timer?
    /// When the current .serious-or-worse streak began; nil whenever below that.
    private var hotSince: Date?

    init(dwell: TimeInterval = 60) {
        self.dwell = dwell
    }

    func start() {
        guard observer == nil else { return }   // already running

        level = Self.map(ProcessInfo.processInfo.thermalState)
        hotSince = level >= .serious ? Date() : nil

        // queue: .main hands us the notification already on the main thread.
        observer = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.reevaluate()
        }

        // Runs on whatever run loop start() was called from — the app's main
        // thread for every real caller — so onChange stays on the main thread
        // without an extra dispatch.
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.reevaluate()
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        timer?.invalidate()
        timer = nil
        hotSince = nil
    }

    // MARK: - Dwell logic

    private func reevaluate() {
        let newLevel = Self.map(ProcessInfo.processInfo.thermalState)
        let now = Date()

        if newLevel >= .serious {
            if hotSince == nil { hotSince = now }
        } else {
            hotSince = nil   // any dip below .serious resets the dwell to zero
        }

        let sustained = hotSince.map { now.timeIntervalSince($0) >= dwell } ?? false

        guard newLevel != level || sustained != isSustainedHot else { return }
        level = newLevel
        isSustainedHot = sustained
        onChange?(level, isSustainedHot)
    }

    private static func map(_ state: ProcessInfo.ThermalState) -> ThermalLevel {
        switch state {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .critical   // fail toward the safer, more alarming reading
        }
    }
}
