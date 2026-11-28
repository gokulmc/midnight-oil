// Moving Claude sessions to QPC and back — models and the pure logic.
//
// Everything here is a plain function of its inputs (paths, session lists, git
// output) so it can be unit-tested without a network. The git recipes live in
// GitRecipes.swift, the QPC side in QPCRemote.swift, and the orchestration (which
// strings these together, stops sessions, and talks to QPC) in HandoffEngine.swift.
//
// The ignored-file filter below has a twin in scripts/qpc/mo-remote (used for the
// return trip). Keep the two identical: same denylist, same caps.

import Foundation

/// What the user calls the remote machine in menus, alerts and notifications: the part of
/// `user@host` after the "@" (first DNS label, unless it is an IP address). The remote helper's
/// Remote Control session names use it too. Set whenever a host is in play; read from any thread.
enum RemoteName {
    private static let lock = NSLock()
    private static var value = "remote"

    static var current: String {
        get { lock.lock(); defer { lock.unlock() }; return value }
        set { lock.lock(); value = newValue; lock.unlock() }
    }

    static func display(host: String) -> String {
        var name = host.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init) ?? host
        let isIP = name.allSatisfy { $0.isNumber || $0 == "." } || name.contains(":")
        if !isIP, let first = name.split(separator: ".").first { name = String(first) }
        return name.isEmpty ? "remote" : name
    }
}

enum Handoff {
    // MARK: - Ignored-file filter constants (twin of mo-remote)

    static let denylist: Set<String> = [
        "node_modules", ".venv", "venv", "__pycache__", ".next", ".turbo", "dist", "build",
        ".build", "DerivedData", "Pods", "target", ".gradle", ".terraform", ".DS_Store", ".stversions",
    ]
    static let fileCap: Int64 = 50 << 20
    static let dirCap: Int64 = 200 << 20

    // MARK: - Names

    /// Claude's transcript folder name: every `[^A-Za-z0-9]` becomes `-`. JS replaces
    /// per UTF-16 code unit, so an astral character becomes two dashes.
    static func encodePath(_ p: String) -> String {
        var out = ""
        for u in p.utf16 {
            if (48...57).contains(u) || (65...90).contains(u) || (97...122).contains(u),
               let s = Unicode.Scalar(u) {
                out.unicodeScalars.append(s)
            } else {
                out.append("-")
            }
        }
        return out
    }

    /// `[a-z0-9-]{1,40}`: lowercase repo name plus a 4-char session-id prefix, so two
    /// sessions in one repo get different tmux names.
    static func slug(repoBase: String, sessionId: String) -> String {
        var base = ""
        for ch in repoBase.lowercased().unicodeScalars {
            let alnum = (ch.value >= 48 && ch.value <= 57) || (ch.value >= 97 && ch.value <= 122)
            let c: Character = alnum ? Character(ch) : "-"
            if c == "-", base.last == "-" || base.isEmpty { continue }   // collapse runs, no leading dash
            base.append(c)
        }
        base = String(base.prefix(35))
        while base.last == "-" { base.removeLast() }
        if base.isEmpty { base = "repo" }
        let id = sessionId.lowercased().unicodeScalars.filter {
            ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 122)
        }
        let prefix = String(String.UnicodeScalarView(id.prefix(4)))
        return prefix.isEmpty ? base : "\(base)-\(prefix)"
    }

    /// The name the phone's Remote Control list shows: "<remote name> · <session name>".
    static func rcName(sessionName: String, repoBase: String, remoteName: String = RemoteName.current) -> String {
        let n = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = (n.isEmpty || n == "unknown") ? repoBase : n
        return remoteName + " · " + String(label.prefix(80))
    }

    /// `user@host`, nothing else. A leading dash would turn it into an ssh option.
    static func isValidHost(_ s: String) -> Bool {
        !s.hasPrefix("-") && s.range(of: #"^[A-Za-z0-9._-]+@[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil
    }

    static func isValidSlug(_ s: String) -> Bool {
        s.range(of: #"^[a-z0-9-]{1,40}$"#, options: .regularExpression) != nil
    }

    // MARK: - Paths

    /// `path` relative to `home` when strictly inside it (symlinks resolved), else nil.
    static func relativeToHome(_ path: String, home: String) -> String? {
        let p = resolved(path), h = resolved(home)
        guard p.hasPrefix(h + "/"), p.count > h.count + 1 else { return nil }
        return String(p.dropFirst(h.count + 1))
    }

    /// Where a session's cwd sits: `rel` is the repo toplevel relative to home (the
    /// same path is used under ~/mo on QPC) and `subdir` is cwd inside the repo.
    static func layout(cwd: String, toplevel: String, home: String) -> (rel: String, subdir: String)? {
        guard let rel = relativeToHome(toplevel, home: home) else { return nil }
        let c = resolved(cwd), t = resolved(toplevel)
        if c == t { return (rel, "") }
        guard c.hasPrefix(t + "/") else { return nil }
        return (rel, String(c.dropFirst(t.count + 1)))
    }

    static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }

    /// True when `path` is `prefix` or inside it (boundary-aware: `/a/b` is not in `/a/bc`).
    static func isInside(_ path: String, prefix: String) -> Bool {
        let p = prefix.hasSuffix("/") && prefix.count > 1 ? String(prefix.dropLast()) : prefix
        return path == p || path.hasPrefix(p + "/")
    }

    // MARK: - Transcripts

    struct Transcript: Equatable {
        let dir: String          // ~/.claude/projects/<encoded>
        let jsonl: String
        let siblingDir: String?  // only when it exists: openrsync errors on a missing source
    }

    /// Tries the cwd as reported, then with symlinks resolved — Claude may have
    /// encoded either, and ~/Code is a symlink into Drive.
    static func transcript(sessionId: String, cwd: String, projectsDir: String) -> Transcript? {
        let fm = FileManager.default
        for c in [cwd, resolved(cwd)] {
            let dir = projectsDir + "/" + encodePath(c)
            let jsonl = dir + "/" + sessionId + ".jsonl"
            if fm.fileExists(atPath: jsonl) {
                let sib = dir + "/" + sessionId
                var isDir: ObjCBool = false
                let has = fm.fileExists(atPath: sib, isDirectory: &isDir) && isDir.boolValue
                return Transcript(dir: dir, jsonl: jsonl, siblingDir: has ? sib : nil)
            }
        }
        return nil
    }

    // MARK: - Session files

    /// Live `.json` files that fail to decode. The watcher silently drops them, but a
    /// live claude behind one can't be moved, so the summary should say so.
    static func unreadableSessionFiles(dir: String) -> [String] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        struct Probe: Decodable { let pid: Int32; let sessionId: String }
        return names.filter { $0.hasSuffix(".json") }.sorted().filter { name in
            guard let pid = Int32(name.dropLast(5)), kill(pid, 0) == 0 || errno == EPERM else { return false }
            guard let data = FileManager.default.contents(atPath: dir + "/" + name) else { return true }
            return (try? JSONDecoder().decode(Probe.self, from: data)) == nil
        }
    }

    // MARK: - Busy / idle

    /// Whether a live session is between turns. Only `.idle` may be signalled.
    enum Readiness: Equatable {
        case idle
        /// Mid-turn: a model response or tool call is in flight, or a background shell is running.
        case busy
        /// Mid-turn, parked on the user (permission prompt, dialog).
        case waiting

        var skipReason: SkipReason? {
            switch self {
            case .idle: return nil
            case .busy: return .busy
            case .waiting: return .waitingForInput
            }
        }
    }

    /// A transcript or status file untouched for this long counts as quiet when the session's own
    /// `status` is missing or unknown.
    static let quietFor: TimeInterval = 10

    /// `status` in `~/.claude/sessions/<pid>.json`. Claude Code's own list of values is
    /// `busy | shell | idle | waiting` (strings in its binary): `shell` is "idle, but a background
    /// shell command is running", which a SIGTERM would kill, so it counts as busy.
    /// Anything else, or no status at all, falls back to quiescence: idle only when neither the
    /// transcript nor the status file has been written for `quietFor`.
    static func readiness(status: String?, statusFileModified: Date?, transcriptModified: Date?,
                          now: Date) -> Readiness {
        switch status {
        case "idle": return .idle
        case "busy", "shell": return .busy
        case "waiting": return .waiting
        default:
            guard let sm = statusFileModified, let tm = transcriptModified else { return .busy }
            return now.timeIntervalSince(sm) >= quietFor && now.timeIntervalSince(tm) >= quietFor ? .idle : .busy
        }
    }

    /// The live reading from disk: the pid's session file plus the transcript's mtime.
    static func readiness(of s: ClaudeSession, sessionsDir: String, projectsDir: String, now: Date = Date()) -> Readiness {
        let file = "\(sessionsDir)/\(s.pid).json"
        var status: String?
        if let data = FileManager.default.contents(atPath: file),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            status = obj["status"] as? String
        }
        func mtime(_ p: String) -> Date? {
            (try? FileManager.default.attributesOfItem(atPath: p))?[.modificationDate] as? Date
        }
        let tm = transcript(sessionId: s.sessionId, cwd: s.cwd, projectsDir: projectsDir).flatMap { mtime($0.jsonl) }
        return readiness(status: status, statusFileModified: mtime(file), transcriptModified: tm, now: now)
    }

    /// Last check before a SIGTERM: the pid's session file still names this session,
    /// so a recycled pid can never be signalled by mistake.
    static func sessionFileMatches(pid: pid_t, sessionId: String, dir: String) -> Bool {
        struct Probe: Decodable { let pid: Int32; let sessionId: String }
        guard let data = FileManager.default.contents(atPath: "\(dir)/\(pid).json"),
              let p = try? JSONDecoder().decode(Probe.self, from: data) else { return false }
        return p.pid == pid && p.sessionId == sessionId
    }

    // MARK: - Grouping

    struct GroupSession: Equatable {
        let session: ClaudeSession
        let subdir: String
    }

    struct RepoGroup: Equatable {
        let toplevel: String
        let rel: String
        var sessions: [GroupSession]
        var base: String { (toplevel as NSString).lastPathComponent }
    }

    /// Sessions → repos. Skips (with a reason) anything outside `home`, not in a repo,
    /// or in a repo whose root is home itself. Two sessions in one repo share a group:
    /// they get one snapshot and one apply.
    static func group(_ sessions: [ClaudeSession], home: String,
                      toplevelOf: (String) -> String?) -> (groups: [RepoGroup], skipped: [SkippedSession]) {
        var order: [String] = []
        var byTop: [String: RepoGroup] = [:]
        var skipped: [SkippedSession] = []
        for s in sessions {
            guard relativeToHome(s.cwd, home: home) != nil else {
                skipped.append(.init(s, resolved(s.cwd) == resolved(home) ? .homeItself : .outsideHome)); continue
            }
            guard let top = toplevelOf(s.cwd) else {
                skipped.append(.init(s, .notARepo)); continue
            }
            guard let l = layout(cwd: s.cwd, toplevel: top, home: home) else {
                skipped.append(.init(s, .outsideHome)); continue
            }
            if byTop[top] == nil { order.append(top); byTop[top] = RepoGroup(toplevel: top, rel: l.rel, sessions: []) }
            byTop[top]?.sessions.append(GroupSession(session: s, subdir: l.subdir))
        }
        return (order.compactMap { byTop[$0] }, skipped)
    }

    // MARK: - Remote naming

    /// Absolute cwd of a session on QPC.
    static func qpcCwd(moRoot: String, rel: String, subdir: String) -> String {
        moRoot + "/" + rel + (subdir.isEmpty ? "" : "/" + subdir)
    }

    // MARK: - Reconcile

    /// A record rebuilt from QPC's own state file; nil when that predates the Mac fields.
    static func record(from s: QPCRemote.SessionState) -> QPCSessionRecord? {
        guard let top = s.macToplevel, let cwd = s.macCwd, let rel = s.rel, let branch = s.branch,
              let base = s.base, let snap = s.snap, let rc = s.rcName else { return nil }
        return QPCSessionRecord(sessionId: s.sessionId, toplevel: top, rel: rel, subdir: s.subdir ?? "",
                                cwd: cwd, branch: branch, base: base, snap: snap, slug: s.slug, rcName: rc,
                                name: s.name ?? "", movedAt: Date(timeIntervalSince1970: TimeInterval(s.startedAt ?? 0)),
                                forkId: s.forkId)
    }

    /// Pure core of `HandoffEngine.reconcile`: line the Mac's records up with what QPC says it runs.
    /// - QPC sessions with no record (and in `scope`, inside `home`) become records;
    /// - pending records QPC doesn't know are dropped (adopt never arrived);
    /// - pending records QPC knows are confirmed.
    /// Records outside `scope` are never touched, so a scoped test run can't adopt or drop
    /// anything unrelated. Retired sessions are skipped: the return trip already took them.
    static func reconcile(records: [QPCSessionRecord], qpc: [QPCRemote.SessionState],
                          scope: HandoffScope, home: String) -> ReconcileResult {
        var out = ReconcileResult()
        var byId = Dictionary(records.map { ($0.sessionId, $0) }, uniquingKeysWith: { a, _ in a })
        let known = Set(qpc.map(\.sessionId))
        for st in qpc where st.status != "retired" {
            if var rec = byId[st.sessionId] {
                if rec.pending == true, scope.includes(cwd: rec.cwd) {
                    rec.pending = nil
                    byId[st.sessionId] = rec
                    out.confirmed.append(rec)
                }
                continue
            }
            guard let cwd = st.macCwd, let top = st.macToplevel else {
                out.unadoptable.append(st.slug)
                continue
            }
            guard scope.includes(cwd: cwd), isInside(top, prefix: home) else { continue }
            guard let rec = record(from: st) else { out.unadoptable.append(st.slug); continue }
            byId[rec.sessionId] = rec
            out.adopted.append(rec)
        }
        for rec in records where rec.pending == true && !known.contains(rec.sessionId) && scope.includes(cwd: rec.cwd) {
            byId[rec.sessionId] = nil
            out.dropped.append(rec)
        }
        out.records = byId.values.sorted { ($0.movedAt, $0.sessionId) < ($1.movedAt, $1.sessionId) }
        return out
    }

    // MARK: - Persisted state

    static func saveRecords(_ r: [String: QPCSessionRecord]) -> Data? { try? JSONEncoder().encode(r) }
    static func loadRecords(_ d: Data?) -> [String: QPCSessionRecord] {
        guard let d, let r = try? JSONDecoder().decode([String: QPCSessionRecord].self, from: d) else { return [:] }
        return r
    }
}

// MARK: - Models

/// One session that now lives on QPC. Kept in Preferences until it is brought back.
struct QPCSessionRecord: Codable, Equatable, Identifiable {
    var id: String { sessionId }
    let sessionId: String
    let toplevel: String       // Mac repo root
    let rel: String            // toplevel relative to home; same path under ~/mo on QPC
    let subdir: String
    let cwd: String            // the session's cwd as Claude reported it (names the transcript folder)
    let branch: String
    let base: String           // Mac HEAD at handoff
    let snap: String           // the snapshot commit that was pushed
    let slug: String           // tmux session is mo-<slug>
    let rcName: String
    let name: String
    let movedAt: Date
    var forkId: String?
    /// True from just before `adopt` is sent until QPC confirms it. A pending record that QPC
    /// doesn't know (reconcile) is dropped; one it does know is confirmed. nil/false = confirmed.
    var pending: Bool? = nil
}

/// What a reconcile pass changed. `records` is the full list after the pass.
struct ReconcileResult: Equatable {
    var records: [QPCSessionRecord] = []
    /// QPC sessions the Mac had no record of, now recorded.
    var adopted: [QPCSessionRecord] = []
    /// Pending records QPC doesn't know; removed (adopt never reached it).
    var dropped: [QPCSessionRecord] = []
    /// Pending records QPC does know; the flag is cleared.
    var confirmed: [QPCSessionRecord] = []
    /// QPC sessions in scope that can't be recorded (started by an older helper: no Mac paths).
    var unadoptable: [String] = []
    var error: String?
    var changed: Bool { !adopted.isEmpty || !dropped.isEmpty || !confirmed.isEmpty }
}

enum HandoffScope: Equatable {
    case all
    /// Only repos QPC has already cloned — what the battery-floor hook may do in 45 s.
    case warmOnly
    case cwdPrefix(String)

    func includes(cwd: String) -> Bool {
        guard case .cwdPrefix(let prefix) = self else { return true }
        // Both spellings must be inside, so a symlink can't pull a real session in.
        return Handoff.isInside(cwd, prefix: prefix)
            && Handoff.isInside(Handoff.resolved(cwd), prefix: Handoff.resolved(prefix))
    }
}

enum SkipReason: Codable, Equatable {
    case outsideHome, homeItself, notARepo, noCommits, detachedHead
    case operationInProgress(String)
    case dirtySubmodules([String])
    case lfsChanges([String])
    case alreadyOnQPC, noTranscript, notWarm, stillRunning, pastDeadline, sessionChanged
    /// Mid-turn when the idle wait ran out. Nothing was signalled.
    case busy
    /// Parked on a prompt for the user (permission, dialog) when the wait ran out. Nothing was signalled.
    case waitingForInput
    /// Idle itself, but another session in the same repo was still working: a repo moves whole or not at all.
    case siblingBusy
    case inspectFailed(String)
    /// The pre-stop snapshot failed: first line of git's error, and whether it smells like an online-only file.
    /// Nothing was stopped.
    case unreadableRepo(String, onlineOnlyHint: Bool)
    /// Online-only (dataless) files found before waiting for anything. Nothing was stopped.
    case onlineOnlyFiles(count: Int, first: String)

    var text: String {
        switch self {
        case .outsideHome: return "outside your home folder"
        case .homeItself: return "in your home folder itself, not inside a repo"
        case .notARepo: return "not in a git repository"
        case .noCommits: return "repository has no commits yet"
        case .detachedHead: return "detached HEAD"
        case .operationInProgress(let op): return "a \(op) is in progress"
        case .dirtySubmodules(let p): return "dirty submodule: " + p.prefix(3).joined(separator: ", ")
        case .lfsChanges(let p): return "changed Git LFS files: " + p.prefix(3).joined(separator: ", ")
        case .alreadyOnQPC: return "this repo already has sessions on \(RemoteName.current); bring them back first"
        case .noTranscript: return "no saved conversation yet"
        case .notWarm: return "repo isn't cloned on \(RemoteName.current) yet (too slow for the battery window)"
        case .stillRunning: return "didn't stop after being asked; nothing was moved, the session is still yours on the Mac"
        case .busy: return "busy — still working when the wait ran out; try again when it's idle"
        case .waitingForInput: return "waiting for your input"
        case .siblingBusy: return "another session in this repo was still busy when the wait ran out; try again when it's idle"
        case .pastDeadline: return "ran out of time"
        case .sessionChanged: return "session file changed before it could be stopped"
        case .inspectFailed(let m): return "couldn't inspect the repo (\(m))"
        case .unreadableRepo(let m, let hint):
            return "couldn't read the repo, so nothing was stopped: \(m)"
                + (hint ? "; files may be online-only in Google Drive. Make them available offline, or keep the repo on local disk." : "")
        case .onlineOnlyFiles(let n, let first):
            return "\(n) file(s) are online-only in Google Drive (e.g. \(first)); make the repo available offline first. Nothing was stopped."
        }
    }
}

struct SkippedSession: Codable, Equatable {
    let sessionId: String
    let name: String
    let cwd: String
    let reason: String
    /// True when the Mac session was already stopped, i.e. the handoff failed midway
    /// (or a return failed after QPC stopped). Counts as a failure; plain rule skips do not.
    let failed: Bool

    init(_ s: ClaudeSession, _ reason: SkipReason) {
        self.init(sessionId: s.sessionId, name: s.name, cwd: s.cwd, reason: reason.text, failed: false)
    }
    init(sessionId: String, name: String, cwd: String, reason: String, failed: Bool) {
        self.sessionId = sessionId; self.name = name; self.cwd = cwd
        self.reason = reason; self.failed = failed
    }
}

struct MovedSession: Codable, Equatable {
    let sessionId: String
    let name: String
    let repo: String
    let slug: String
    var forkId: String?
    /// "running", "starting" (QPC hadn't confirmed in time), "needsTrust" (claude on QPC is waiting
    /// for the user to accept its one-time folder-trust prompt) or "failed".
    var status: String
    var error: String?
    /// Something worth knowing about how this one was moved (shown under it in the summary).
    var note: String?
}

struct IgnoredStats: Codable, Equatable {
    let repo: String
    var files = 0
    var bytes: Int64 = 0
    var skipped: [String] = []
    var error: String?
}

struct MoveResult: Codable, Equatable {
    var moved: [MovedSession] = []
    var skipped: [SkippedSession] = []
    var ignored: [IgnoredStats] = []
    var unreadable: [String] = []
    var preflightError: String?

    var hadFailure: Bool {
        preflightError != nil || skipped.contains { $0.failed } || moved.contains { $0.status == "failed" || $0.status == "needsTrust" }
    }
}

struct RestoredSession: Codable, Equatable {
    let sessionId: String
    let name: String
    let repo: String
    /// The forked session that continued on QPC — the one to `claude --resume`.
    let forkId: String?
    /// Set when the code came back but the conversation copy didn't.
    var note: String?
}

struct BringBackResult: Codable, Equatable {
    var restored: [RestoredSession] = []
    var skipped: [SkippedSession] = []
    var ignored: [IgnoredStats] = []
    var preflightError: String?
    /// Sessions QPC was running that this Mac had lost track of (found by reconcile) …
    var reconciled: [String] = []
    /// … and "pending" records for sessions that never reached QPC, removed.
    var droppedPending = 0

    var hadFailure: Bool { preflightError != nil || skipped.contains { $0.failed } }
}
