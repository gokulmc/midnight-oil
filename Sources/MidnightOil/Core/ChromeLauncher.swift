// Opens Chrome in the Primary profile on claude.ai, so the Claude in Chrome
// extension starts and attaches to Claude Code.
//
// `open -n` on purpose: Chrome's process singleton forwards the profile + URL to
// a running instance (even a windowless --no-startup-window one) or starts Chrome
// fresh, so one command covers quit / other profile's window / background mode.
//
// isHostRunning is a process scan taken when the menu opens (no monitor). It
// proves only that the extension's native host is alive for this user — not that
// the extension is signed in, or that a Claude Code session has picked the browser.

import AppKit
import Darwin

enum ChromeLauncher {
    static let bundleID = "com.google.Chrome"
    /// Primary. Hardcoded on purpose: guessing from `Extensions/` dirs could
    /// silently pick another account.
    static let profileDirectory = "Default"
    static let url = "https://claude.ai"

    enum LaunchError: LocalizedError {
        case openFailed(Int32, String)

        var errorDescription: String? {
            switch self {
            case let .openFailed(code, output):
                let detail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                return "open failed (exit \(code))" + (detail.isEmpty ? "" : ": \(detail)")
            }
        }
    }

    @MainActor static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil
    }

    /// Scoped to this user and the exact argv token, so another user's host can't match.
    static func isHostRunning() -> Bool {
        SleepHold.shell("/usr/bin/pgrep", ["-U", "\(getuid())", "-f", "--", "--chrome-native-host"])?.status == 0
    }

    static func open() throws {
        guard let r = SleepHold.shell("/usr/bin/open", ["-n", "-b", bundleID, "--args",
                                                        "--profile-directory=\(profileDirectory)", url]) else {
            throw LaunchError.openFailed(-1, "could not launch /usr/bin/open")
        }
        guard r.status == 0 else { throw LaunchError.openFailed(r.status, r.output) }
    }
}
