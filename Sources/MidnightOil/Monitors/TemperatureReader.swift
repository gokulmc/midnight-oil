// Real CPU die temperature on Apple Silicon.
//
// Why this and not something simpler, established by probing 2026-08-11:
//   • `powermetrics` requires root, and `sudo -n` refuses it (not in our rule).
//   • There is no `smc` sampler on this chip — only `thermal`, which reports
//     thermal *pressure*, not degrees.
//   • ProcessInfo.thermalState is already used for the guard, but it's a
//     four-level enum, not a number.
//
// That leaves IOHIDEventSystemClient — the same private API iStat Menus and
// Stats use. Resolved via dlsym so there's no bridging header and no link-time
// dependency on private symbols. PRIVATE API: fine for a self-signed tool,
// would be rejected by the App Store.
//
// The machine exposes 64 temperature sensors; `tdie*` are the CPU die probes.
// Averaging them is what the established tools report as "CPU temperature" —
// a single sensor is noisy and picks up whichever core happened to spike.

import Foundation

final class TemperatureReader {
    private typealias CreateFn = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias SetMatchingFn = @convention(c) (AnyObject?, CFDictionary?) -> Int32
    private typealias CopyServicesFn = @convention(c) (AnyObject?) -> Unmanaged<CFArray>?
    private typealias CopyEventFn = @convention(c) (AnyObject?, Int32, Int32, Int32) -> Unmanaged<AnyObject>?
    private typealias GetFloatFn = @convention(c) (AnyObject?, Int32) -> Double
    private typealias CopyPropertyFn = @convention(c) (AnyObject?, CFString?) -> Unmanaged<AnyObject>?

    private static let eventTypeTemperature: Int32 = 15
    private static let appleVendorPage: Int32 = 0xff00
    private static let temperatureSensorUsage: Int32 = 0x0005

    private var handle: UnsafeMutableRawPointer?
    private var client: AnyObject?
    private var copyServices: CopyServicesFn?
    private var copyEvent: CopyEventFn?
    private var getFloat: GetFloatFn?
    private var copyProperty: CopyPropertyFn?

    /// Sensor discovery is the expensive part, so the client is built once and
    /// reused. Failure is permanent — if the symbols aren't there, they won't
    /// appear later, so don't retry every read.
    private var unavailable = false

    init() { setUp() }

    deinit { if let h = handle { dlclose(h) } }

    private func setUp() {
        guard let h = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW) else {
            unavailable = true; return
        }
        handle = h
        func sym<T>(_ name: String, _ t: T.Type) -> T? {
            guard let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: t)
        }
        guard let create = sym("IOHIDEventSystemClientCreate", CreateFn.self),
              let setMatching = sym("IOHIDEventSystemClientSetMatching", SetMatchingFn.self),
              let services = sym("IOHIDEventSystemClientCopyServices", CopyServicesFn.self),
              let event = sym("IOHIDServiceClientCopyEvent", CopyEventFn.self),
              let float = sym("IOHIDEventGetFloatValue", GetFloatFn.self) else {
            unavailable = true; return
        }
        copyServices = services
        copyEvent = event
        getFloat = float
        copyProperty = sym("IOHIDServiceClientCopyProperty", CopyPropertyFn.self)

        guard let c = create(kCFAllocatorDefault)?.takeRetainedValue() else {
            unavailable = true; return
        }
        _ = setMatching(c, [
            "PrimaryUsagePage": Self.appleVendorPage,
            "PrimaryUsage": Self.temperatureSensorUsage,
        ] as CFDictionary)
        client = c
    }

    /// Average of the CPU die sensors, in Celsius. nil when unreadable — the
    /// caller must treat that as "unknown", never as "cool".
    func cpuDieCelsius() -> Double? {
        guard !unavailable, let client,
              let copyServices, let copyEvent, let getFloat,
              let services = copyServices(client)?.takeRetainedValue() as? [AnyObject]
        else { return nil }

        var sum = 0.0, count = 0
        for svc in services {
            let name = (copyProperty?(svc, "Product" as CFString)?.takeRetainedValue() as? String) ?? ""
            guard name.contains("tdie") else { continue }
            guard let ev = copyEvent(svc, Self.eventTypeTemperature, 0, 0)?.takeRetainedValue() else { continue }
            let v = getFloat(ev, Self.eventTypeTemperature << 16)
            // Sensors occasionally report 0 or garbage while idle; a plausible
            // band keeps one bad probe from dragging the average.
            guard v > 5, v < 130 else { continue }
            sum += v; count += 1
        }
        guard count > 0 else { return nil }
        return sum / Double(count)
    }
}
