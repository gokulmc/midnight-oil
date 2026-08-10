// Rejoins a configured Wi-Fi network (typically an iPhone Personal Hotspot).
//
// HARD LIMIT, established by probing on 2026-08-10 and not fixable here: this can
// only join a hotspot that is ALREADY BROADCASTING. It cannot switch a phone's
// hotspot on. That path is Instant Hotspot, which macOS drives over Bluetooth
// through private frameworks with no public API. The only supported way to get it
// is System Settings > Wi-Fi > "Auto-Join Hotspot: Automatically".
//
// So a failure here is frequently correct behaviour, not a defect. It must report
// cleanly and stop, never spin retrying on a machine in a bag.

import Foundation
import CoreWLAN
import Security

final class HotspotJoiner {
    enum JoinError: LocalizedError {
        case noInterface
        case noPasswordStored(String)
        case notBroadcasting(String)
        case associateFailed(String)

        var errorDescription: String? {
            switch self {
            case .noInterface:
                return "No Wi-Fi interface available."
            case .noPasswordStored(let ssid):
                return "No saved password for \"\(ssid)\". Set it from the menu."
            case .notBroadcasting(let ssid):
                return "\"\(ssid)\" isn't broadcasting — the hotspot is probably off. macOS can only wake it via Auto-Join Hotspot."
            case .associateFailed(let msg):
                return "Couldn't join: \(msg)"
            }
        }
    }

    private let service = "com.gokulmc.midnightoil.hotspot"

    /// Backoff so a bagged laptop can't hammer the radio. Attempts are cheap but
    /// scanning wakes the Wi-Fi chip, which costs battery precisely when battery
    /// is the thing we're protecting.
    private var lastAttempt: Date?
    private var consecutiveFailures = 0

    var canAttemptNow: Bool {
        guard let last = lastAttempt else { return true }
        // Capped at 5 min so a 30-minute outage still gets ~10 attempts rather
        // than giving up into 10-minute gaps — the hotspot may appear at any point.
        let backoff = min(pow(2.0, Double(consecutiveFailures)) * 30, 300)   // 30s → 5 min
        return Date().timeIntervalSince(last) >= backoff
    }

    func resetBackoff() {
        consecutiveFailures = 0
        lastAttempt = nil
    }

    /// Synchronous and blocking — call it off the main thread.
    func join(ssid: String) throws {
        lastAttempt = Date()
        do {
            guard let iface = CWWiFiClient.shared().interface() else { throw JoinError.noInterface }
            guard let password = readPassword(ssid: ssid) else { throw JoinError.noPasswordStored(ssid) }

            // scanForNetworks needs Location authorization on macOS 14+. Without it
            // this throws or returns empty, which surfaces as notBroadcasting.
            let found = try iface.scanForNetworks(withName: ssid)
            guard let network = found.first(where: { $0.ssid == ssid }) else {
                throw JoinError.notBroadcasting(ssid)
            }

            try iface.associate(to: network, password: password)
            consecutiveFailures = 0
        } catch let e as JoinError {
            consecutiveFailures += 1
            throw e
        } catch {
            consecutiveFailures += 1
            throw JoinError.associateFailed(error.localizedDescription)
        }
    }

    // MARK: - Keychain

    func savePassword(_ password: String, ssid: String) -> Bool {
        deletePassword(ssid: ssid)
        guard let data = password.data(using: .utf8) else { return false }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ssid,
            kSecValueData as String: data,
            // Needs to work with the lid shut and the screen locked.
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        return SecItemAdd(query as CFDictionary, nil) == errSecSuccess
    }

    func readPassword(ssid: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ssid,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    func deletePassword(ssid: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: ssid,
        ]
        return SecItemDelete(query as CFDictionary) == errSecSuccess
    }
}
