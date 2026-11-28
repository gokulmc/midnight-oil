// Orchestrates a handoff in either direction. Blocking: call it from a background
// queue. Preferences are never touched here; records and the warm list go out through
// `hooks`, which are delivered on the main queue.
//
// A session that is mid-turn is never signalled: SIGTERM would kill the command it is running.
// The engine first waits (bounded) for every session in the repo to be idle, with the first clone
// on QPC running meanwhile, and re-reads the status right before each SIGTERM.
//
// Order of risk: everything that can fail without side effects (inspection, transcript
// lookup, the online-only-file scan, the first clone on QPC, and a full PRE-STOP SNAPSHOT of the
// worktree) happens BEFORE a Mac session is stopped. A repo whose files can't be read (an
// online-only Google Drive file makes `git add` time out) is skipped with nothing stopped. The
// snapshot is then taken again after the stop; if that one fails, the pre-stop one is used. After
// the stop, a failure is reported as `failed` so the summary can say the session is now stopped
// and how to resume it here.

import Foundation

final class HandoffEngine: @unchecked Sendable {
    struct Hooks {
        var progress: (String) -> Void = { _ in }
        var recordAdded: (QPCSessionRecord) -> Void = { _ in }
        var recordRemoved: (String) -> Void = { _ in }
        var warmAdded: (String) -> Void = { _ in }
        /// Called at most once per move, with the number of sessions that are not idle yet.
        var waitingForIdle: (Int) -> Void = { _ in }
    }

    let remote: QPCRemote
    let home: String
    var hooks = Hooks()
    var sessionsDir = NSHomeDirectory() + "/.claude/sessions"
    var projectsDir = NSHomeDirectory() + "/.claude/projects"
    var stopWait: TimeInterval = 10
    var adoptConfirmWait: TimeInterval = 25
    /// How long a move waits (overall, not per session) for busy sessions to go idle.
    var idleWait: TimeInterval = 120
    var idlePoll: TimeInterval = 1
    /// Where a session's busy/idle state comes from. Injected so tests can script it.
    var readiness: ((ClaudeSession) -> Handoff.Readiness)?
    /// Injected so tests can't signal real processes.
    var terminate: (pid_t) -> Void = { _ = kill($0, SIGTERM) }
    var isAlive: (pid_t) -> Bool = { kill($0, 0) == 0 || errno == EPERM }
    /// The full temp-index snapshot (tree + commit), about 60 s at most. Injected so tests can fail it.
    var snapshotter: (String) throws -> GitOps.Snapshot = { try GitOps.snapshotWithTree($0, budget: 60) }
    /// Repos under this folder are scanned for online-only files before anything else.
    var cloudStorageRoot: String
    var datalessScan: (String) -> Dataless.Scan = { Dataless.scan(repo: $0) }
    /// Push of the snapshot to QPC. Injected so tests don't need a real ssh.
    var pusher: (_ repo: String, _ head: String, _ snap: String, _ ids: [String]) throws -> Void = {
        try GitOps.push($0, head: $1, snap: $2, sessionIds: $3)
    }

    init(remote: QPCRemote, home: String = NSHomeDirectory()) {
        self.remote = remote
        self.home = home
        self.cloudStorageRoot = home + "/Library/CloudStorage"
    }

    private func main(_ f: @escaping () -> Void) { DispatchQueue.main.async(execute: f) }
    /// Runs `f` on the main queue and waits for it. For the record hooks that must have landed in
    /// Preferences before the next step (an ssh that can't be undone) goes out.
    private func mainSync(_ f: () -> Void) {
        if Thread.isMainThread { f() } else { DispatchQueue.main.sync(execute: f) }
    }
    private func readiness(of s: ClaudeSession) -> Handoff.Readiness {
        if let r = readiness { return r(s) }
        return Handoff.readiness(of: s, sessionsDir: sessionsDir, projectsDir: projectsDir)
    }
    private func say(_ s: String) { let h = hooks.progress; main { h(s) } }

    // MARK: - Mac → QPC

    private struct Partial {
        var moved: [MovedSession] = []
        var skipped: [SkippedSession] = []
        var ignored: [IgnoredStats] = []
    }

    /// `idleUntil`: how long busy sessions are waited for (default: `idleWait` from after the preflight).
    /// Sessions still mid-turn then are skipped untouched.
    func moveToQPC(scope: HandoffScope, deadline: Date = .distantFuture, idleUntil: Date? = nil,
                   sessions: [ClaudeSession],
                   warm: Set<String>, existing: [QPCSessionRecord]) -> MoveResult {
        var result = MoveResult()
        result.unreadable = Handoff.unreadableSessionFiles(dir: sessionsDir)

        let candidates = sessions.filter { scope.includes(cwd: $0.cwd) }
        guard !candidates.isEmpty else { return result }

        let grouped = Handoff.group(candidates, home: home, toplevelOf: GitOps.toplevel)
        result.skipped += grouped.skipped
        let onQPC = Set(existing.map { Handoff.resolved($0.toplevel) })
        var groups: [(g: Handoff.RepoGroup, branch: String, head: String)] = []
        for g in grouped.groups {
            if onQPC.contains(Handoff.resolved(g.toplevel)) {
                result.skipped += g.sessions.map { SkippedSession($0.session, .alreadyOnQPC) }
                continue
            }
            // Local, cheap, and side-effect free: weed out repos that can't move before any network.
            switch GitOps.inspect(g.toplevel) {
            case .skip(let r): result.skipped += g.sessions.map { SkippedSession($0.session, r) }
            case .ok(let branch, let head): groups.append((g, branch, head))
            }
        }
        // Nothing movable: don't bother QPC (or fail a preflight over nothing).
        guard !groups.isEmpty else { return result }

        let ping: QPCRemote.Ping
        do { ping = try remote.preflight() }
        catch { result.preflightError = error.localizedDescription; return result }

        let waitUntil = idleUntil ?? Date().addingTimeInterval(idleWait)
        let notIdle = groups.filter { scope != .warmOnly || warm.contains($0.g.rel) }
            .flatMap(\.g.sessions).filter { isAlive($0.session.pid) && readiness(of: $0.session) != .idle }.count
        if notIdle > 0 { let h = hooks.waitingForIdle; main { h(notIdle) } }

        let lock = NSLock()
        let done = DispatchGroup()
        for (g, branch, head) in groups {
            done.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let p = self.moveRepo(g, branch: branch, head: head, ping: ping, scope: scope,
                                      deadline: deadline, waitUntil: waitUntil, warm: warm)
                lock.lock()
                result.moved += p.moved; result.skipped += p.skipped; result.ignored += p.ignored
                lock.unlock()
                done.leave()
            }
        }
        done.wait()
        result.moved.sort { $0.name < $1.name }
        return result
    }

    private func moveRepo(_ g: Handoff.RepoGroup, branch: String, head: String, ping: QPCRemote.Ping,
                          scope: HandoffScope, deadline: Date, waitUntil: Date, warm: Set<String>) -> Partial {
        var out = Partial()
        let repo = g.toplevel
        let repoBase = g.base

        func skipAll(_ gs: [Handoff.GroupSession], _ r: SkipReason) {
            out.skipped += gs.map { SkippedSession($0.session, r) }
        }
        func failAll(_ gs: [Handoff.GroupSession], _ why: String) {
            out.skipped += gs.map {
                SkippedSession(sessionId: $0.session.sessionId, name: $0.session.name, cwd: $0.session.cwd,
                               reason: "\(why). The Mac session was stopped; resume it here with `claude --resume \($0.session.sessionId)`.",
                               failed: true)
            }
        }

        guard Date() < deadline else { skipAll(g.sessions, .pastDeadline); return out }

        // 1. (inspection already passed in moveToQPC)
        let wasWarm = warm.contains(g.rel)
        var isWarm = wasWarm
        if scope == .warmOnly && !isWarm { skipAll(g.sessions, .notWarm); return out }

        // 2. Every session needs a saved conversation to resume.
        var movable: [(gs: Handoff.GroupSession, t: Handoff.Transcript)] = []
        for gs in g.sessions {
            if let t = Handoff.transcript(sessionId: gs.session.sessionId, cwd: gs.session.cwd, projectsDir: projectsDir) {
                movable.append((gs, t))
            } else {
                skipAll([gs], .noTranscript)
            }
        }
        guard !movable.isEmpty else { return out }

        // 2b. Online-only files (Google Drive): cheap lstat scan, before anything slow or risky.
        // A listing that fails or times out falls through; the pre-stop snapshot still protects.
        if Dataless.isUnderCloudStorage(repo, root: cloudStorageRoot),
           case .dataless(let n, let first) = datalessScan(repo) {
            skipAll(movable.map(\.gs), .onlineOnlyFiles(count: n, first: first))
            return out
        }

        // 3. QPC must have the repo — still no side effect on the Mac sessions. This is the slow
        // step, so it runs while step 4 waits for the sessions to go idle.
        let url = remote.gitURL(moRoot: ping.moRoot, rel: g.rel)
        func prepare() throws {
            say("Preparing \(repoBase) on \(RemoteName.current)…")
            _ = try remote.prepare(rel: g.rel, originURL: GitOps.originURL(repo), branch: branch)
            main { [hooks] in hooks.warmAdded(g.rel) }
            isWarm = true
        }
        var prepareError: Error?
        let preparing = DispatchGroup()
        preparing.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try GitOps.ensureRemote(repo, url: url)
                if !isWarm { try prepare() }
            } catch { prepareError = error }
            preparing.leave()
        }

        // 4. Wait until every session in the repo is idle. Nothing is signalled, snapshotted or sent
        // before that; a repo moves whole or not at all.
        let waitEnd = min(waitUntil, deadline)
        let idle = awaitIdle(movable.map(\.gs), until: waitEnd)
        preparing.wait()
        if !idle.isEmpty {
            for (gs, r) in idle { skipAll([gs], r) }
            return out
        }
        if let e = prepareError { skipAll(movable.map(\.gs), .inspectFailed(e.localizedDescription)); return out }

        // 4b. Pre-stop snapshot S1, while the sessions are still running and idle. If the repo can't
        // be read, nothing has been stopped yet and nothing ever will be.
        say("Checking \(repoBase) can be read…")
        let s1: GitOps.Snapshot
        do { s1 = try snapshotter(repo) }
        catch {
            let full = error.localizedDescription
            skipAll(movable.map(\.gs), .unreadableRepo(Self.firstLine(full), onlineOnlyHint: Self.looksOnlineOnly(full)))
            return out
        }
        guard Date() < deadline else { skipAll(movable.map(\.gs), .pastDeadline); return out }

        // 5a. Stop the Mac sessions (point of no return for them). `stop` re-checks idle first.
        say("Stopping \(movable.count) session(s) in \(repoBase)…")
        let (stopped, survivors) = stop(movable.map(\.gs), waitUntil: waitEnd)
        for (gs, reason) in survivors { skipAll([gs], reason) }
        let live = movable.filter { m in stopped.contains { $0.session.sessionId == m.gs.session.sessionId } }
        guard !live.isEmpty else { return out }
        let liveGS = live.map(\.gs)

        // 5b. Snapshot S2 now that nothing is writing; fall back to S1 (the session was idle at S1 and
        // the gap is seconds) if it fails. Then push it (and its base) to refs/mo/* on QPC.
        var snap = s1.commit
        var snapNote: String?
        do {
            let s2 = try snapshotter(repo)
            snap = s2.commit
            if s2.tree != s1.tree { say("\(repoBase) changed between the pre-stop and post-stop snapshots; using the later one") }
        } catch {
            snapNote = "used the pre-stop snapshot; the post-stop one failed: \(Self.firstLine(error.localizedDescription))"
        }
        do {
            for l in live { try GitOps.setRef(repo, "refs/mo/\(l.gs.session.sessionId)", snap) }
        } catch { failAll(liveGS, "Snapshot failed: \(error.localizedDescription)"); return out }

        guard Date() < deadline else { failAll(liveGS, "Ran out of time before pushing"); return out }
        say("Sending \(repoBase) to \(RemoteName.current)…")
        let ids = live.map(\.gs.session.sessionId)
        do {
            do { try pusher(repo, head, snap, ids) }
            catch where wasWarm {
                // A warm repo that QPC no longer has (deleted by hand): re-prepare once.
                try prepare()
                try pusher(repo, head, snap, ids)
            }
        } catch { failAll(liveGS, "Push to \(RemoteName.current) failed: \(error.localizedDescription)"); return out }

        // 6. Git-ignored files (.env etc.) go to a staging dir that adopt merges in after the
        // snapshot is applied. Best effort: a failure costs these, never code.
        out.ignored.append(sendIgnored(repo: repo, stageDirs: ids.map { ping.staging + "/" + $0 }, deadline: deadline))

        // 7. Per session: transcript, adopt, record.
        for l in live {
            let s = l.gs.session
            let qcwd = Handoff.qpcCwd(moRoot: ping.moRoot, rel: g.rel, subdir: l.gs.subdir)
            let enc = ping.projects + "/" + Handoff.encodePath(qcwd)
            guard Date() < deadline else { failAll([l.gs], "Ran out of time before starting it on \(RemoteName.current)"); continue }
            do {
                try remote.push(paths: [l.t.jsonl] + (l.t.siblingDir.map { [$0] } ?? []), toDir: enc)
            } catch { failAll([l.gs], "Couldn't copy the conversation: \(error.localizedDescription)"); continue }

            guard Date() < deadline else { failAll([l.gs], "Ran out of time before starting it on \(RemoteName.current)"); continue }
            let slug = Handoff.slug(repoBase: repoBase, sessionId: s.sessionId)
            let rcName = Handoff.rcName(sessionName: s.name, repoBase: repoBase, remoteName: remote.displayName)

            var m = MovedSession(sessionId: s.sessionId, name: s.name, repo: repo, slug: slug,
                                 forkId: nil, status: "starting", error: nil, note: snapNote)
            let rec = QPCSessionRecord(sessionId: s.sessionId, toplevel: repo, rel: g.rel, subdir: l.gs.subdir,
                                       cwd: s.cwd, branch: branch, base: head, snap: snap, slug: slug,
                                       rcName: rcName, name: s.name, movedAt: Date(), forkId: nil)
            switch startOnQPC(rec) {
            case .started: break
            case .refused(let why): failAll([l.gs], why); continue
            case .unknown(let why): failAll([l.gs], why); continue
            }
            confirmAdopt(&m, deadline: deadline)
            out.moved.append(m)
        }
        return out
    }

    /// First non-empty line of an error, without a trailing full stop.
    static func firstLine(_ s: String) -> String {
        var l = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? s
        while l.hasSuffix(".") { l.removeLast() }
        return l
    }

    /// Does this git error look like a file that couldn't be read because it is online-only?
    static func looksOnlineOnly(_ s: String) -> Bool {
        let l = s.lowercased()
        return ["timed out", "timeout", "dataless"].contains { l.contains($0) }
    }

    enum StartOutcome: Equatable {
        case started
        /// QPC answered and started nothing. The record is gone again.
        case refused(String)
        /// The reply never came (timeout, dropped link): QPC may be running it. The pending
        /// record stays, and `reconcile` settles it.
        case unknown(String)
    }

    /// Record first, adopt second. If the Mac dies (or sleeps) between the adopt ssh and its reply,
    /// QPC runs a session the Mac would otherwise know nothing about; the pending record (and,
    /// failing that, `reconcile` reading QPC's state) is what lets "Bring back" find it.
    func startOnQPC(_ rec: QPCSessionRecord) -> StartOutcome {
        var pending = rec
        pending.pending = true
        mainSync { hooks.recordAdded(pending) }
        let drop = { [self] in let sid = rec.sessionId; mainSync { hooks.recordRemoved(sid) } }
        do {
            let a = try remote.adopt(rel: rec.rel, subdir: rec.subdir, branch: rec.branch, base: rec.base,
                                     snap: rec.snap, sessionId: rec.sessionId, slug: rec.slug, rcName: rec.rcName,
                                     macToplevel: rec.toplevel, macCwd: rec.cwd, name: rec.name)
            if a.alreadyRunning == true {
                drop()
                return .refused("tmux session mo-\(rec.slug) already exists on \(RemoteName.current)")
            }
        } catch let f as QPCRemote.Failure {
            switch f {
            case .remote, .helperMissing:
                // QPC said no (or never ran the helper): nothing started over there.
                drop()
                return .refused("\(RemoteName.current) couldn't start it: \(f.localizedDescription)")
            default:
                return .unknown("Couldn't confirm \(RemoteName.current) started it (\(f.localizedDescription)). It may be running there: "
                                + "“Bring Sessions Back to Mac” will find it")
            }
        } catch {
            return .unknown("Couldn't confirm \(RemoteName.current) started it (\(error.localizedDescription)). It may be running there: "
                            + "“Bring Sessions Back to Mac” will find it")
        }
        mainSync { hooks.recordAdded(rec) }   // confirmed: pending cleared
        return .started
    }

    /// Adopt returns at once; give QPC a bounded moment to say whether claude came up.
    private func confirmAdopt(_ m: inout MovedSession, deadline: Date) {
        let until = min(Date().addingTimeInterval(adoptConfirmWait), deadline)
        while Date() < until {
            if let st = try? remote.state(sessionId: m.sessionId) {
                if st.status == "running" { m.status = "running"; m.forkId = st.forkId; return }
                if st.status == "failed" { m.status = "failed"; m.error = st.error; return }
                // Not a failure: tmux is alive and waiting for the user to answer once.
                if st.status == "needsTrust" { m.status = "needsTrust"; m.error = st.error; return }
            }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    private func sendIgnored(repo: String, stageDirs: [String], deadline: Date) -> IgnoredStats {
        var stats = IgnoredStats(repo: repo)
        do {
            let r = try IgnoredFilter.list(repo: repo)
            stats.skipped = r.skipped.map { "\($0.path) (\($0.reason))" }
            let left = deadline.timeIntervalSinceNow
            guard left > 5 else {
                if !r.kept.isEmpty { stats.error = "no time left to copy ignored files" }
                return stats
            }
            // One stage per session (each adopt merges and deletes its own); the first
            // transfer is real, the rest are cheap local copies on QPC's side of the wire.
            for dir in stageDirs {
                try remote.pushFiles(r.kept.map(\.path), from: repo, toDir: dir,
                                     timeout: min(QPCRemote.rsyncTimeout, left))
            }
            stats.files = r.kept.count
            stats.bytes = r.bytes
        } catch { stats.error = error.localizedDescription }
        return stats
    }

    /// Polls (every `idlePoll`) until every live session in `gs` is idle at the same moment, or
    /// `until` passes. Returns empty when all are ready; otherwise one skip reason per session and
    /// nothing has been signalled. A session whose process is gone has nothing left to wait for.
    private func awaitIdle(_ gs: [Handoff.GroupSession], until: Date) -> [(Handoff.GroupSession, SkipReason)] {
        func check() -> [(Handoff.GroupSession, Handoff.Readiness)] {
            gs.map { ($0, isAlive($0.session.pid) ? readiness(of: $0.session) : .idle) }
        }
        var last = check()
        while last.contains(where: { $0.1 != .idle }) && Date() < until {
            Thread.sleep(forTimeInterval: min(idlePoll, max(0, until.timeIntervalSinceNow)))
            last = check()
        }
        guard last.contains(where: { $0.1 != .idle }) else { return [] }
        return last.map { ($0.0, $0.1.skipReason ?? .siblingBusy) }
    }

    /// SIGTERM, then wait up to `stopWait` for the pids to go. A pid that is already
    /// gone counts as stopped; one whose session file no longer names it isn't signalled.
    /// The status is read again immediately before each SIGTERM; a session that went busy in the
    /// meantime is waited for (until `waitUntil`) and, failing that, left alone and skipped.
    private func stop(_ gs: [Handoff.GroupSession], waitUntil: Date) -> (stopped: [Handoff.GroupSession],
                                                        survivors: [(Handoff.GroupSession, SkipReason)]) {
        var waiting: [Handoff.GroupSession] = []
        var stopped: [Handoff.GroupSession] = []
        var survivors: [(Handoff.GroupSession, SkipReason)] = []
        // Everything idle at one instant, before the first signal goes out.
        let notReady = awaitIdle(gs, until: waitUntil)
        if !notReady.isEmpty { return ([], notReady) }
        for g in gs {
            let s = g.session
            if !isAlive(s.pid) { stopped.append(g); continue }
            guard Handoff.sessionFileMatches(pid: s.pid, sessionId: s.sessionId, dir: sessionsDir) else {
                survivors.append((g, .sessionChanged)); continue
            }
            if let why = awaitIdle([g], until: waitUntil).first?.1 { survivors.append((g, why)); continue }
            terminate(s.pid)
            waiting.append(g)
        }
        let until = Date().addingTimeInterval(stopWait)
        while !waiting.isEmpty && Date() < until {
            stopped += waiting.filter { !isAlive($0.session.pid) }
            waiting.removeAll { !isAlive($0.session.pid) }
            if !waiting.isEmpty { Thread.sleep(forTimeInterval: 0.1) }
        }
        for g in waiting { survivors.append((g, .stillRunning)) }
        return (stopped, survivors)
    }

    // MARK: - QPC → Mac

    /// Line this Mac's records up with what QPC actually runs (see `Handoff.reconcile`), delivering
    /// the changes through the hooks. Blocking. Called at launch and before every bring-back.
    @discardableResult
    func reconcile(scope: HandoffScope, records: [QPCSessionRecord]) -> ReconcileResult {
        let reply: QPCRemote.ListReply
        do { reply = try remote.list() }
        catch {
            var r = ReconcileResult(records: records)
            r.error = error.localizedDescription
            return r
        }
        let r = Handoff.reconcile(records: records, qpc: reply.sessions, scope: scope, home: home)
        mainSync {
            for rec in r.adopted + r.confirmed { hooks.recordAdded(rec) }
            for rec in r.dropped { hooks.recordRemoved(rec.sessionId) }
        }
        return r
    }

    func bringBack(scope: HandoffScope, records: [QPCSessionRecord]) -> BringBackResult {
        var result = BringBackResult()
        // Nothing in scope AND nothing to learn from QPC: only a reconcile can tell, and it
        // needs the connection, so the preflight comes first.
        let ping: QPCRemote.Ping
        do { ping = try remote.preflight(requireLogin: false) }
        catch {
            if records.contains(where: { scope.includes(cwd: $0.cwd) }) { result.preflightError = error.localizedDescription }
            return result
        }
        let rec = reconcile(scope: scope, records: records)
        result.reconciled = rec.adopted.map { $0.name.isEmpty ? ($0.cwd as NSString).lastPathComponent : $0.name }
        result.droppedPending = rec.dropped.count
        let mine = rec.records.filter { scope.includes(cwd: $0.cwd) }
        guard !mine.isEmpty else { return result }

        let byRepo = Dictionary(grouping: mine, by: \.toplevel)
        let lock = NSLock()
        let done = DispatchGroup()
        for (_, recs) in byRepo {
            done.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let r = self.bringBackRepo(recs.sorted { $0.movedAt < $1.movedAt }, ping: ping)
                lock.lock()
                result.restored += r.restored; result.skipped += r.skipped; result.ignored += r.ignored
                lock.unlock()
                done.leave()
            }
        }
        done.wait()
        result.restored.sort { $0.name < $1.name }
        return result
    }

    private func bringBackRepo(_ recs: [QPCSessionRecord], ping: QPCRemote.Ping)
        -> (restored: [RestoredSession], skipped: [SkippedSession], ignored: [IgnoredStats]) {
        var skipped: [SkippedSession] = []
        func fail(_ rs: [QPCSessionRecord], _ why: String, failed: Bool) {
            skipped += rs.map { SkippedSession(sessionId: $0.sessionId, name: $0.name, cwd: $0.cwd,
                                               reason: why, failed: failed) }
        }
        guard let first = recs.first else { return ([], [], []) }
        let repo = first.toplevel, branch = first.branch

        // Cheap Mac-side checks first: if the Mac moved on, leave QPC running.
        do { try GitOps.macPrecheck(repo, sid: first.sessionId, branch: branch) }
        catch { fail(recs, error.localizedDescription, failed: false); return ([], skipped, []) }

        say("Stopping \(RemoteName.current) sessions in \((repo as NSString).lastPathComponent)…")
        var retired: [(rec: QPCSessionRecord, r: QPCRemote.RetireReply)] = []
        for rec in recs {
            do { retired.append((rec, try remote.retire(sessionId: rec.sessionId))) }
            catch { fail([rec], "Couldn't stop it on \(RemoteName.current): \(error.localizedDescription)", failed: true) }
        }
        guard let last = retired.last else { return ([], skipped, []) }
        let okRecs = retired.map(\.rec)

        if last.r.branch != branch {
            fail(okRecs, "On \(RemoteName.current) the session moved to branch \(last.r.branch); its work is in refs/mo/\(last.rec.sessionId)-back on \(RemoteName.current)", failed: true)
            return ([], skipped, [])
        }
        do {
            try GitOps.ensureRemote(repo, url: remote.gitURL(moRoot: ping.moRoot, rel: first.rel))
            let o = try GitOps.returnToMac(repo, sid: first.sessionId, branch: branch, backSid: last.rec.sessionId)
            say("Mac is at \(o.head.prefix(8))")
        } catch {
            fail(okRecs, "Couldn't restore the code: \(error.localizedDescription)", failed: true)
            return ([], skipped, [])
        }

        // Ignored files: newer wins, so a stale QPC copy never overwrites a Mac edit.
        var stats = IgnoredStats(repo: repo)
        do {
            let ig = try remote.ignored(rel: first.rel)
            stats.skipped = ig.skipped.map { "\($0.path) (\($0.reason))" }
            try remote.pullFiles(ig.files, fromDir: ping.moRoot + "/" + first.rel, to: repo)
            stats.files = ig.files.count
            stats.bytes = ig.bytes
        } catch { stats.error = error.localizedDescription }

        var restored: [RestoredSession] = []
        for (rec, r) in retired {
            var note: String?
            if let fork = r.forkId {
                var paths = [r.encodedDir + "/" + fork + ".jsonl"]
                if r.forkHasDir { paths.append(r.encodedDir + "/" + fork) }
                do { try remote.pull(remotePaths: paths, toDir: projectsDir + "/" + Handoff.encodePath(rec.cwd)) }
                catch { note = "conversation copy failed: \(error.localizedDescription)" }
            }
            try? remote.forget(sessionId: rec.sessionId)
            GitOps.cleanupRefs(repo, sid: rec.sessionId)
            let sid = rec.sessionId
            main { [hooks] in hooks.recordRemoved(sid) }
            restored.append(RestoredSession(sessionId: sid, name: rec.name, repo: repo,
                                            forkId: r.forkId, note: note))
        }
        return (restored, skipped, [stats])
    }
}
