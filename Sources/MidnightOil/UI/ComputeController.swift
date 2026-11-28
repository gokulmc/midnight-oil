// The "Compute" menu section's behaviour (Remote Compute, opt-in): move sessions to the
// remote machine, bring them back, open one in Terminal, turn the feature on/off, and the
// opt-in battery-floor hook. All the slow work runs on
// background queues (HandoffEngine blocks); this class only decides, asks, and reports.
//
// Alerts are presented via DispatchQueue.main.async, never MainActor.run: that call
// never fires while another NSAlert's modal run loop is up.

import AppKit

@MainActor
final class ComputeController {
    struct Env {
        var notify: (String) -> Void
        var present: (_ title: String, _ body: String) -> Void
        var sessions: () -> [ClaudeSession]
        /// Posts an event line to the phone feed, then calls back (also when ntfy is off).
        var pushToPhone: (_ event: String, _ completion: @escaping () -> Void) -> Void
    }

    private let env: Env
    private let prefs = Preferences.shared
    private(set) var busy = false
    /// slug → tmux alive, from the last background `list`; shown on the next menu open.
    private(set) var alive: [String: Bool] = [:]
    private var listing = false

    init(env: Env) { self.env = env }

    var records: [QPCSessionRecord] {
        prefs.qpcSessions.values.sorted { ($0.movedAt, $0.sessionId) < ($1.movedAt, $1.sessionId) }
    }

    var menuState: MenuBuilder.ComputeState {
        .init(records: records, alive: alive, busy: busy, canMove: !env.sessions().isEmpty, name: name)
    }

    /// The remote machine's display name ("qpc" for q@qpc).
    private var name: String { RemoteName.display(host: prefs.qpcHost) }

    private func makeEngine() -> HandoffEngine? {
        guard prefs.computeEnabled, let remote = QPCRemote(host: prefs.qpcHost) else { return nil }
        let engine = HandoffEngine(remote: remote)
        let prefs = self.prefs
        engine.hooks.recordAdded = { r in
            var all = prefs.qpcSessions
            all[r.sessionId] = r
            prefs.qpcSessions = all
        }
        engine.hooks.recordRemoved = { sid in
            var all = prefs.qpcSessions
            all[sid] = nil
            prefs.qpcSessions = all
        }
        engine.hooks.warmAdded = { rel in
            var w = prefs.warmRepos
            if !w.contains(rel) { w.append(rel); prefs.warmRepos = w }
        }
        let notify = env.notify
        engine.hooks.waitingForIdle = { n in notify("Waiting for \(n) busy session\(n == 1 ? "" : "s") to finish their turn…") }
        return engine
    }

    private func badHost() {
        env.present("Remote Compute isn't set up",
                    "“\(prefs.qpcHost)” isn't a usable user@host. Use “Remote Compute…” to set it up.")
    }

    private func confirm(_ title: String, _ body: String, _ ok: String) -> Bool {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "Cancel")
        return a.runModal() == .alertFirstButtonReturn
    }

    // MARK: - Mac → remote

    func moveSessions() {
        guard !busy else { return }
        let sessions = env.sessions()
        guard !sessions.isEmpty else {
            env.present("No Claude sessions", "There are no live Claude Code sessions on this Mac to move.")
            return
        }
        guard let engine = makeEngine() else { badHost(); return }
        let list = sessions.prefix(8).map { "• \($0.name.isEmpty ? "untitled" : $0.name)  \($0.displayPath)" }
            .joined(separator: "\n")
        guard confirm("Move \(sessions.count) session\(sessions.count == 1 ? "" : "s") to \(name)?", """
            \(list)\(sessions.count > 8 ? "\n…" : "")

            A session in the middle of a turn is never interrupted: it is waited for (up to 2 minutes) \
            and skipped if it is still working. Each idle session is stopped here, its code (including uncommitted changes) and conversation are \
            copied straight to \(name) over ssh, and it resumes there in tmux. Nothing goes to GitHub. \
            Git-ignored files such as .env are copied to \(name) too.
            """, "Move") else { return }

        busy = true
        env.notify("Moving \(sessions.count) session\(sessions.count == 1 ? "" : "s") to \(name)…")
        let warm = Set(prefs.warmRepos), existing = Array(prefs.qpcSessions.values)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = engine.moveToQPC(scope: .all, sessions: sessions, warm: warm, existing: existing)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                let okCount = r.moved.filter { $0.status != "failed" && $0.status != "needsTrust" }.count
                if okCount > 0 {
                    self.env.notify("\(okCount) session\(okCount == 1 ? "" : "s") on \(self.name). Reconnect from the phone or “Open \(self.name) Session”.")
                }
                let s = HandoffSummary.move(r)
                self.env.present(s.title, s.body)
            }
        }
    }

    // MARK: - Remote → Mac

    func bringBack() {
        guard !busy else { return }
        let recs = records
        guard !recs.isEmpty else { return }
        guard let engine = makeEngine() else { badHost(); return }
        guard confirm("Bring \(recs.count) session\(recs.count == 1 ? "" : "s") back to this Mac?", """
            Each \(name) session is asked to exit, then its code (commits and uncommitted changes) is \
            restored here, along with its conversation. A repo you've edited on this Mac since the move \
            is left alone.
            """, "Bring Back") else { return }

        busy = true
        env.notify("Bringing \(recs.count) session\(recs.count == 1 ? "" : "s") back from \(name)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = engine.bringBack(scope: .all, records: recs)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if !r.restored.isEmpty { self.env.notify("\(r.restored.count) session(s) back on this Mac.") }
                let s = HandoffSummary.bringBack(r)
                self.env.present(s.title, s.body)
            }
        }
    }

    // MARK: - Reconcile

    /// At launch: if the Mac died or slept mid-handoff, the remote may be running a session this Mac has
    /// no record of (or this Mac has a pending record it never heard of). Background, silent
    /// unless it found something; a failure (remote unreachable, Tailscale off) is not worth a word.
    func reconcileInBackground() {
        guard !busy, let engine = makeEngine() else { return }
        busy = true
        let recs = Array(prefs.qpcSessions.values)
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let r = engine.reconcile(scope: .all, records: recs)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                if !r.adopted.isEmpty {
                    self.env.notify("\(r.adopted.count) session\(r.adopted.count == 1 ? " is" : "s are") still on \(self.name) from an earlier handoff. Use “Bring Sessions Back to Mac”.")
                }
            }
        }
    }

    // MARK: - List / open

    /// Called when the menu opens. Never blocks, never polls: the answer shows on the next open.
    func refreshList() {
        guard prefs.computeEnabled, !listing, !busy, !records.isEmpty, let remote = QPCRemote(host: prefs.qpcHost) else { return }
        listing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let reply = try? remote.list()
            DispatchQueue.main.async {
                guard let self else { return }
                self.listing = false
                if let reply {
                    self.alive = Dictionary(reply.sessions.map { ($0.slug, $0.alive ?? false) },
                                            uniquingKeysWith: { _, b in b })
                }
            }
        }
    }

    /// Terminal gets the command as an osascript argument, never interpolated into the script.
    func open(slug: String) {
        guard let cmd = QPCRemote.attachCommand(host: prefs.qpcHost, slug: slug) else { badHost(); return }
        let script = """
        on run argv
            tell application "Terminal"
                activate
                do script (item 1 of argv)
            end tell
        end run
        """
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let r = SleepHold.shell("/usr/bin/osascript", ["-e", script, cmd], timeout: 30)
            if r?.status != 0 {
                DispatchQueue.main.async {
                    self?.env.present("Couldn't open Terminal", r?.output ?? "osascript failed")
                }
            }
        }
    }

    // MARK: - Settings: Remote Compute on/off

    /// "Remote Compute…": explains and turns it on (after a connection test), or shows the host
    /// with Change Host / Turn Off.
    func configureRemoteCompute() {
        guard !busy else {
            env.present("Midnight Oil is busy", "Wait for the current move to finish, then try again.")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
        if prefs.computeEnabled { showEnabledDialog() } else { promptForHost(turningOn: true) }
    }

    private func showEnabledDialog() {
        let alert = NSAlert()
        alert.messageText = "Remote Compute is on"
        alert.informativeText = "Sessions move to \(prefs.qpcHost)."
        alert.addButton(withTitle: "Change Host…")
        alert.addButton(withTitle: "Turn Off")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn: promptForHost(turningOn: false)
        case .alertSecondButtonReturn: turnOff()
        default: break
        }
    }

    private func turnOff() {
        let n = records.count
        guard n == 0 else {
            env.present("Bring sessions back first",
                        "\(n) session\(n == 1 ? " is" : "s are") still on \(name). Use “Bring Sessions Back to Mac”, then turn Remote Compute off.")
            return
        }
        prefs.computeEnabled = false
    }

    /// Asks for user@host, tests the connection in the background and enables/saves only on success.
    private func promptForHost(turningOn: Bool) {
        let alert = NSAlert()
        alert.messageText = turningOn ? "Turn on Remote Compute" : "Change Remote Compute host"
        alert.informativeText = """
        Move your live Claude Code sessions to an always-on machine and back, with their code and conversation.

        You need a Mac or Linux machine you can reach with ssh without a password (for example over Tailscale SSH), with git, rsync, tmux, python3 and Claude Code installed and logged in.
        """
        alert.addButton(withTitle: turningOn ? "Turn On" : "Save")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.stringValue = prefs.qpcHost
        field.placeholderString = "user@host"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let host = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Handoff.isValidHost(host), let remote = QPCRemote(host: host) else {
            env.present("That isn't a valid host", "Use the form user@host, for example me@my-server.")
            return
        }
        let previous = prefs.qpcHost
        busy = true
        env.notify("Checking the connection to \(remote.displayName)…")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try remote.preflight() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false
                switch result {
                case .success:
                    self.prefs.qpcHost = host
                    self.prefs.computeEnabled = true
                    RemoteName.current = remote.displayName
                    self.env.present(turningOn ? "Remote Compute is on" : "Host changed",
                                     "Connected to \(host), and Claude is logged in there. Midnight Oil's small helper is installed in ~/mo on that machine.")
                case .failure(let error):
                    // Back to naming the host that is actually in use.
                    if Handoff.isValidHost(previous) { RemoteName.current = RemoteName.display(host: previous) }
                    self.env.present(turningOn ? "Couldn't turn on Remote Compute" : "Couldn't change the host",
                                     error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Battery-floor hook

    /// Runs inside GuardEngine's pre-sleep window. `done` is called exactly once, always:
    /// pref off (or Remote Compute off), nothing to move, remote unreachable, deadline hit — all end in done().
    func handoffBeforeSleep(deadline: Date, done: @escaping () -> Void) {
        let once = Once(done)
        guard prefs.computeEnabled, prefs.handoffBeforeBatterySleep, !busy, let engine = makeEngine() else { once.fire(); return }
        let sessions = env.sessions()
        guard !sessions.isEmpty else { once.fire(); return }

        busy = true
        let warm = Set(prefs.warmRepos), existing = Array(prefs.qpcSessions.values)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            // 5 s of slack so the push and the sleep itself still fit in the window.
            // Busy sessions are waited for until 10 s before the window closes, never interrupted.
            let r = engine.moveToQPC(scope: .warmOnly, deadline: deadline.addingTimeInterval(-5),
                                     idleUntil: deadline.addingTimeInterval(-10), sessions: sessions, warm: warm, existing: existing)
            DispatchQueue.main.async {
                guard let self else { once.fire(); return }
                self.busy = false
                if let line = HandoffSummary.batteryPush(r) {
                    self.env.notify(line)
                    self.env.pushToPhone(line) { once.fire() }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { once.fire() }   // never wait longer
                } else {
                    if let e = r.preflightError { self.env.notify("Couldn't hand off to \(self.name) before sleep: \(e)") }
                    once.fire()
                }
            }
        }
    }
}

/// Runs a closure at most once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var f: (() -> Void)?
    init(_ f: @escaping () -> Void) { self.f = f }
    func fire() {
        lock.lock(); let g = f; f = nil; lock.unlock()
        g?()
    }
}
