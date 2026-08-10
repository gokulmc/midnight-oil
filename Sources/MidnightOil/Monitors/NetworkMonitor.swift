// Reachability via NWPathMonitor.
//
// Deliberately NOT based on SSID. Probing on 2026-08-10 found that with the Mac
// demonstrably online through an iPhone hotspot (en0 = 172.20.10.3), both
// `networksetup -getairportnetwork` and `system_profiler` reported no/redacted
// network, because macOS 14+ gates SSID reads behind Location Services. Anything
// keyed off SSID would have called that an outage. Path status has no such gate.

import Foundation
import Network

final class NetworkMonitor: NetworkMonitoring {
    private(set) var state: NetworkState = .unknown
    var onChange: ((NetworkState) -> Void)?

    private var monitor: NWPathMonitor?
    private let queue = DispatchQueue(label: "com.gokulmc.midnightoil.network")

    func start() {
        guard monitor == nil else { return }
        let m = NWPathMonitor()
        m.pathUpdateHandler = { [weak self] path in self?.handle(path) }
        m.start(queue: queue)
        monitor = m
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }

    private func handle(_ path: NWPath) {
        let next = NetworkState(isOnline: path.status == .satisfied,
                                isExpensive: path.isExpensive,
                                interface: Self.label(for: path))
        DispatchQueue.main.async { [weak self] in
            guard let self, next != self.state else { return }
            self.state = next
            self.onChange?(next)
        }
    }

    /// A hotspot link reports .wifi and isExpensive, which is exactly the
    /// distinction worth showing in the menu.
    private static func label(for path: NWPath) -> String {
        guard path.status == .satisfied else { return "—" }
        if path.usesInterfaceType(.wifi) { return path.isExpensive ? "Wi-Fi (hotspot)" : "Wi-Fi" }
        if path.usesInterfaceType(.wiredEthernet) { return "Wired" }
        if path.usesInterfaceType(.cellular) { return "Cellular" }
        return "Connected"
    }
}
