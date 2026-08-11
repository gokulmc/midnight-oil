// Publishes Mac status to an ntfy topic so a phone widget can show it.
//
// Two audiences, one message:
//   • X-Title  = human text, what the ntfy app shows in the banner.
//   • body     = compact JSON, what the Scriptable widget parses.
// Putting JSON in the body keeps widget parsing exact instead of scraping prose.
//
// Heartbeats go out at Priority: min so a post every 15 minutes doesn't mean a
// banner every 15 minutes — the widget still reads them, the phone stays quiet.
// Only guard events (battery floor, thermal, network) escalate.
//
// The topic name IS the only authentication ntfy.sh offers, so it is generated
// with 96 bits of randomness and never derived from anything guessable.

import Foundation

final class Notifier {
    enum Priority: String {
        case min = "min"        // silent — heartbeats
        case normal = "default"
        case high = "high"      // guard tripped; worth a buzz
    }

    struct Status {
        var percent: Int
        var onAC: Bool
        var isCharging: Bool
        var holding: Bool
        var parked: String?
        var network: String
        var thermal: String
        var sessions: Int
    }

    private let session = URLSession(configuration: {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 15
        c.waitsForConnectivity = false      // offline is normal here; fail fast
        return c
    }())

    private var lastPostedPercent: Int?
    private var lastPostAt: Date?

    /// 96 bits — the topic is the only thing standing between this and a public feed.
    static func generateTopic() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "mo-" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// True when enough has changed to be worth a post: a guard event, a 5% move,
    /// or the heartbeat interval elapsing. Avoids chatting for no reason.
    func shouldPost(percent: Int, intervalMinutes: Int, force: Bool) -> Bool {
        if force { return true }
        guard let last = lastPostAt else { return true }
        if let lp = lastPostedPercent, abs(lp - percent) >= 5 { return true }
        return Date().timeIntervalSince(last) >= Double(max(1, intervalMinutes)) * 60
    }

    func post(_ s: Status, topic: String, priority: Priority = .min, event: String? = nil) {
        guard !topic.isEmpty, let url = URL(string: "https://ntfy.sh/\(topic)") else { return }

        let payload: [String: Any] = [
            "pct": s.percent,
            "ac": s.onAC,
            "chg": s.isCharging,
            "hold": s.holding,
            "parked": s.parked as Any,
            "net": s.network,
            "thermal": s.thermal,
            "sessions": s.sessions,
            // Epoch seconds. The phone needs this to render staleness — a reading
            // three hours old shown as current is worse than showing nothing.
            "t": Int(Date().timeIntervalSince1970),
            // Pre-formatted so the phone side is one lookup, no string building.
            // Apple Shortcuts is a poor place to do formatting; the Mac has all
            // the context anyway.
            "txt": title(for: s, event: event),
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = body
        req.setValue(title(for: s, event: event), forHTTPHeaderField: "X-Title")
        req.setValue(priority.rawValue, forHTTPHeaderField: "X-Priority")
        req.setValue(s.onAC ? "electric_plug" : "battery", forHTTPHeaderField: "X-Tags")

        lastPostedPercent = s.percent
        lastPostAt = Date()

        // Fire and forget. A failed post must never affect the sleep hold — being
        // offline is one of the states this is meant to report on.
        session.dataTask(with: req).resume()
    }

    private func title(for s: Status, event: String?) -> String {
        if let event { return "MacBook — \(event)" }
        let power = s.onAC ? (s.isCharging ? "charging" : "on adapter") : "on battery"
        let mode = s.holding ? "holding awake" : (s.parked.map { _ in "paused" } ?? "normal sleep")
        return "MacBook \(s.percent)% · \(power) · \(mode)"
    }
}
