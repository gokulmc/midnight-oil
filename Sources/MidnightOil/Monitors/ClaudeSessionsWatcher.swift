// Watches ~/.claude/sessions/*.json for currently-live Claude Code sessions.
//
// Claude Code writes one file per process (<pid>.json) but does not reliably
// clean them up on exit, so "a file exists" is not "a session is live" — every
// entry is cross-checked against the process table with kill(pid, 0). This
// matters because GuardEngine auto-releases the sleep hold once the live count
// hits zero; a stale file wrongly counted as live would keep a laptop awake in
// a bag for nothing.

import Foundation
import Dispatch

final class ClaudeSessionsWatcher: ClaudeSessionsWatching {
    private(set) var sessions: [ClaudeSession] = []
    var onChange: (([ClaudeSession]) -> Void)?

    private let pollInterval: TimeInterval
    private let sessionsDir: URL

    private var timer: Timer?
    private var dirSource: DispatchSourceFileSystemObject?

    init(pollInterval: TimeInterval = 10) {
        self.pollInterval = pollInterval
        self.sessionsDir = URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(".claude/sessions", isDirectory: true)
    }

    func start() {
        guard timer == nil else { return }   // idempotent: no double-registration
        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        watchDirectory()
        refresh()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        dirSource?.cancel()
        dirSource = nil
    }

    /// Synchronous re-scan. Safe to call from the polling timer, the directory
    /// watch, or externally (e.g. GuardEngine's own dwell-check tick).
    func refresh() {
        let scanned = scan().sorted { $0.name < $1.name }
        guard scanned != sessions else { return }
        sessions = scanned
        deliver(scanned)
    }

    // MARK: - Directory watch

    /// Best-effort: the sessions directory may not exist (Claude Code has never
    /// run) or may briefly disappear during rotation. Polling alone still
    /// covers new sessions in that case, so a failure here is not fatal.
    private func watchDirectory() {
        guard dirSource == nil else { return }
        let fd = open(sessionsDir.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { [weak self] in self?.refresh() }
        source.setCancelHandler { close(fd) }
        source.resume()
        dirSource = source
    }

    // MARK: - Scan

    private func scan() -> [ClaudeSession] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: sessionsDir, includingPropertiesForKeys: nil
        ) else {
            return []   // directory missing entirely — nothing live
        }
        let decoder = JSONDecoder()
        return entries
            .filter { $0.pathExtension == "json" }
            .compactMap { url -> ClaudeSession? in
                guard let data = try? Data(contentsOf: url),
                      let raw = try? decoder.decode(RawSession.self, from: data),
                      Self.isAlive(raw.pid) else { return nil }
                return raw.session
            }
    }

    /// A file whose process is gone must never count as live. EPERM means the
    /// process exists but is owned by another user — still alive. Only ESRCH
    /// (no such process) means dead.
    private static func isAlive(_ pid: pid_t) -> Bool {
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Doesn't capture `self` — only the callback value and the (Sendable)
    /// payload — so this is safe to hop onto the main queue from any thread.
    private func deliver(_ list: [ClaudeSession]) {
        if Thread.isMainThread {
            onChange?(list)
        } else {
            let callback = onChange
            DispatchQueue.main.async { callback?(list) }
        }
    }

    // MARK: - Wire format

    /// `status` is intentionally absent — most session files never set it, so
    /// liveness is decided purely by `isAlive`, never by this field. Everything
    /// but pid/sessionId is optional; the schema is not uniform across Claude
    /// Code versions.
    private struct RawSession: Decodable {
        let pid: pid_t
        let sessionId: String
        let cwd: String?
        let name: String?
        let kind: String?
        let entrypoint: String?

        var session: ClaudeSession {
            ClaudeSession(
                pid: pid,
                sessionId: sessionId,
                cwd: cwd ?? "unknown",
                name: name ?? "",
                kind: kind ?? "unknown",
                entrypoint: entrypoint ?? "unknown"
            )
        }
    }
}
