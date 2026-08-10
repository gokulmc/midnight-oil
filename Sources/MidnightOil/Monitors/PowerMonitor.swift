// Reads system power state via IOKit's power-source APIs. Two independent paths
// feed the same PowerState: an IOKit notification for prompt reaction to
// plug/unplug and charge-state edges, and a 30s poll as backstop, because
// battery-percentage ticks don't reliably fire a notification of their own.

import Foundation
import IOKit.ps

/// C callback for IOPSNotificationCreateRunLoopSource — must be capture-free to
/// convert to a C function pointer, so the monitor instance travels via context.
private func powerSourcesChanged(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue().refresh()
}

final class PowerMonitor: PowerMonitoring {
    private(set) var state: PowerState
    var onChange: ((PowerState) -> Void)?

    private var runLoopSource: CFRunLoopSource?
    private var timer: Timer?
    private var isRunning = false

    init() {
        state = Self.readState()
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        state = Self.readState()

        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource(powerSourcesChanged, context)?
            .takeRetainedValue() {
            runLoopSource = source
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }

        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        timer?.invalidate()
        timer = nil
    }

    /// Shared by the IOKit callback and the poll timer. Only fires onChange when
    /// the reading actually moved, so the 30s backstop doesn't spam identical state.
    fileprivate func refresh() {
        let new = Self.readState()
        guard new != state else { return }
        state = new
        deliver(new)
    }

    private func deliver(_ s: PowerState) {
        // Capture the closure itself, not self, so the hop to main doesn't send a
        // non-Sendable class instance across the queue boundary. `onChange` is only
        // ever mutated on the main thread (GuardEngine wires it up in start()), so
        // handing it to the main queue this way is safe despite not being Sendable.
        nonisolated(unsafe) let callback = onChange
        if Thread.isMainThread {
            callback?(s)
        } else {
            DispatchQueue.main.async { callback?(s) }
        }
    }

    private static func readState() -> PowerState {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return .unknown }

        var percent = -1
        var source = PowerSource.unknown
        var isCharging = false

        for src in list {
            guard let d = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue()
                    as? [String: Any] else { continue }
            if let cur = d[kIOPSCurrentCapacityKey] as? Int,
               let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 {
                percent = Int((Double(cur) / Double(max)) * 100.0)
            }
            if let s = d[kIOPSPowerSourceStateKey] as? String {
                source = (s == kIOPSACPowerValue) ? .ac : .battery
            }
            isCharging = (d[kIOPSIsChargingKey] as? Bool) ?? false
        }

        return PowerState(percent: percent, source: source, isCharging: isCharging)
    }
}
