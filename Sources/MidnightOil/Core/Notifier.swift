// Publishes Mac status to an ntfy topic so a phone widget can show it.
//
// The body is what every subscriber DISPLAYS, so it holds human text, not JSON.
// An earlier version put JSON there for machine parsing and it rendered as a wall
// of braces in Notification Center. The structured fields bought nothing once the
// phone side became a Shortcut that just shows a line.
//
// X-Title must be pure ASCII: HTTP headers are latin-1, so a UTF-8 middle dot
// arrives as mojibake ("MacBook 77% ? charging"). Separators are transliterated
// for the header and left intact in the UTF-8 body.
//
// Heartbeats go out at Priority: low — visible at a glance, but no sound and no
// vibration. Only guard events (battery floor, thermal, network) escalate and buzz.
//
// The topic name IS the only authentication ntfy.sh offers, so it is generated
// with 96 bits of randomness and never derived from anything guessable.

import Foundation

final class Notifier {
    enum Priority: String {
        /// Heartbeats. Visible in Notification Center but no sound or vibration —
        /// "min" would also suppress the banner, and the notification IS the
        /// display here, so it has to be seen.
        case low = "low"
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
        var cpuCelsius: Double?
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
    private var lastPostedBucket: Int?

    /// Posts land on IST wall-clock boundaries (10:00, 11:00 …) rather than
    /// drifting from whenever the app happened to launch. Pinned to Asia/Kolkata
    /// explicitly so it stays aligned even if the Mac travels.
    private static let ist = TimeZone(identifier: "Asia/Kolkata") ?? .current

    /// Epoch shifted by the IST offset, floored to the interval. For a 60-minute
    /// interval that lands on UTC :30, which is IST :00.
    static func bucket(_ d: Date, intervalMinutes: Int) -> Int {
        let interval = Double(max(1, intervalMinutes) * 60)
        let offset = Double(ist.secondsFromGMT(for: d))
        return Int(floor((d.timeIntervalSince1970 + offset) / interval))
    }

    /// 96 bits — the topic is the only thing standing between this and a public feed.
    static func generateTopic() -> String {
        var bytes = [UInt8](repeating: 0, count: 12)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return "mo-" + bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// One heartbeat per clock bucket. An earlier version also posted on a 5%
    /// battery move, but lid-closed drain runs 0.27–0.57 %/min — that fires every
    /// ~10-18 min and quietly defeats the interval. Guard events (force: true)
    /// still send immediately; those are the ones worth knowing now.
    func shouldPost(percent: Int, intervalMinutes: Int, force: Bool) -> Bool {
        if force { return true }
        return Self.bucket(Date(), intervalMinutes: intervalMinutes) != lastPostedBucket
    }

    func post(_ s: Status, topic: String, priority: Priority = .low,
              event: String? = nil, intervalMinutes: Int = 60, completion: (() -> Void)? = nil) {
        guard !topic.isEmpty, let url = URL(string: "https://ntfy.sh/\(topic)") else { completion?(); return }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(detail(for: s, event: event).utf8)
        req.setValue(asciiSafe(headline(for: s)), forHTTPHeaderField: "X-Title")
        req.setValue(priority.rawValue, forHTTPHeaderField: "X-Priority")
        req.setValue(s.onAC ? "electric_plug" : "battery", forHTTPHeaderField: "X-Tags")

        lastPostedPercent = s.percent
        lastPostAt = Date()
        // Guard events shouldn't consume the hour's heartbeat slot.
        if event == nil { lastPostedBucket = Self.bucket(lastPostAt!, intervalMinutes: intervalMinutes) }

        // Fire and forget. A failed post must never affect the sleep hold — being
        // offline is one of the states this is meant to report on.
        session.dataTask(with: req) { _, _, _ in completion?() }.resume()
    }

    /// Bold line in the notification. Kept short and ASCII-clean.
    private func headline(for s: Status) -> String {
        s.percent >= 0 ? "MacBook \(s.percent)%" : "MacBook"
    }

    /// The displayed body. UTF-8, so typographic separators are safe here.
    private func detail(for s: Status, event: String?) -> String {
        if let event { return event }
        var parts: [String] = []
        parts.append(s.onAC ? (s.isCharging ? "charging" : "on adapter") : "on battery")
        if s.holding { parts.append("holding awake") }
        else if let p = s.parked { parts.append(p.replacingOccurrences(of: "Paused — ", with: "paused, ")) }
        else { parts.append("normal sleep") }
        parts.append(s.network)
        if let c = s.cpuCelsius { parts.append("CPU \(Int(c.rounded()))°C") }
        if s.thermal != "Nominal" { parts.append("thermal \(s.thermal.lowercased())") }
        parts.append("\(s.sessions) session\(s.sessions == 1 ? "" : "s")")
        return parts.joined(separator: " · ")
    }

    /// HTTP headers are latin-1. Anything non-ASCII arrives mangled, so
    /// transliterate rather than ship mojibake.
    private func asciiSafe(_ str: String) -> String {
        let mapped = str
            .replacingOccurrences(of: "·", with: "-")
            .replacingOccurrences(of: "—", with: "-")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "\u{2019}", with: "'")
        return String(mapped.unicodeScalars.filter { $0.isASCII })
    }
}
