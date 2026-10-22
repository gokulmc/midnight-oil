// The privileged mechanism: the one place that touches the SleepDisabled flag.
//
// Measured behaviour that shapes this file (Phase 0, 2026-08-09):
// clearing SleepDisabled does NOT put the Mac to sleep. Clamshell sleep is
// evaluated at the lid-close *event*, so clearing the flag while the lid is
// already shut only re-arms it for the next close — the machine stays awake and
// keeps draining. Verified: watchdog cleared the flag at 08:42:42 and the Mac was
// still awake, lid shut, at 08:50. Therefore any guard-initiated release must
// actively force sleep, or the guard does nothing at all.

import Foundation
import IOKit

final class SleepHold {
    private let pmset = "/usr/bin/pmset"
    private let sudo = "/usr/bin/sudo"

    private(set) var isHolding: Bool = false
    private(set) var heldSince: Date?

    /// Fires after a release that the user didn't ask for, so the UI can say why.
    var onUnexpectedRelease: ((ReleaseReason) -> Void)?

    init() {
        isHolding = Self.readSleepDisabled()
        if isHolding { heldSince = Date() }   // adopted an existing hold (e.g. after a crash)
    }

    // MARK: - State reads (no privileges needed)

    /// Truth from pmset, not from our own cached flag.
    static func readSleepDisabled() -> Bool {
        guard let out = shell("/usr/bin/pmset", ["-g"])?.output else { return false }
        for line in out.split(separator: "\n") where line.contains("SleepDisabled") {
            return line.contains("1")
        }
        return false
    }

    /// True when the lid is shut. Read straight from IOPMrootDomain — this is what
    /// decides whether a release needs to force sleep.
    static func isLidClosed() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                  IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }

        guard let prop = IORegistryEntryCreateCFProperty(
            service, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() else { return false }

        return (prop as? Bool) ?? false
    }

    /// Whether the sudoers rule is installed. Cheap enough to call on menu open.
    static func isAuthorized() -> Bool {
        // -n never prompts; -l lists whether this exact command is permitted.
        let r = shell("/usr/bin/sudo", ["-n", "-l", "/usr/bin/pmset", "-a", "disablesleep", "1"])
        return r?.status == 0
    }

    // MARK: - Mutations

    func hold() throws {
        guard !isHolding else { return }
        try setDisableSleep(true)
        isHolding = true
        heldSince = Date()
    }

    func release(reason: ReleaseReason) throws {
        // Always clear the flag, even if we think we aren't holding — a stale flag
        // from a crashed run is exactly the case worth being defensive about.
        try setDisableSleep(false)
        let wasHolding = isHolding
        isHolding = false
        heldSince = nil

        // The critical bit: clearing the flag is not enough while the lid is shut.
        if reason.shouldForceSleep && Self.isLidClosed() {
            forceSleepNow()
        }
        if wasHolding && reason != .userToggle {
            onUnexpectedRelease?(reason)
        }
    }

    /// Sleep the machine now, independent of whether we're holding.
    ///
    /// Needed because releasing the hold does not sleep a lid-shut Mac, so a Mac
    /// we woke can sit there awake after a guard has let go. Refuses when the lid
    /// is open: that means someone is present, and macOS's own idle rules apply.
    @discardableResult
    func sleepIfLidClosed() -> Bool {
        guard Self.isLidClosed() else { return false }
        forceSleepNow()
        return true
    }

    /// Best effort — never throws. If we've already cleared the flag, failing to
    /// force sleep degrades to "machine stays awake", not to a stuck hold.
    private func forceSleepNow() {
        if Self.shell(pmset, ["sleepnow"])?.status == 0 { return }
        _ = Self.shell(sudo, ["-n", pmset, "sleepnow"])
    }

    private func setDisableSleep(_ on: Bool) throws {
        let value = on ? "1" : "0"
        guard let r = Self.shell(sudo, ["-n", pmset, "-a", "disablesleep", value]) else {
            throw HoldError.commandFailed(-1, "could not launch sudo")
        }
        guard r.status == 0 else {
            // sudo exits 1 with a password prompt suppressed when the rule is missing.
            if !Self.isAuthorized() { throw HoldError.notAuthorized }
            throw HoldError.commandFailed(r.status, r.output)
        }
        // Trust the hardware, not the exit code.
        let actual = Self.readSleepDisabled()
        guard actual == on else {
            throw HoldError.commandFailed(0, "pmset reported success but SleepDisabled is \(actual ? 1 : 0)")
        }
    }

    // MARK: - Process helper

    /// Shared with ChromeLauncher. Absolute path + argv (no shell), stdout and stderr
    /// merged, synchronous.
    @discardableResult
    static func shell(_ path: String, _ args: [String]) -> (status: Int32, output: String)? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(data: data, encoding: .utf8) ?? "")
    }
}
