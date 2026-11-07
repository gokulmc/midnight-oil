import XCTest
@testable import MidnightOil

/// Drives the real engine against a scripted QPC. No real process is ever signalled.
final class HandoffEngineTests: XCTestCase {
    struct Rig {
        let home: String, repo: String, sessionsDir: String, projectsDir: String
        let session: ClaudeSession
    }

    private func rig() -> Rig {
        let home = T.tempDir("eng")
        let repo = home + "/proj"
        T.initRepo(repo)
        T.write(repo + "/a.txt", "1"); T.git(repo, "add", "-A"); T.git(repo, "commit", "-qm", "i")
        let sid = "11111111-2222-3333-4444-555555555555"
        let projects = home + "/.claude/projects"
        T.write("\(projects)/\(Handoff.encodePath(repo))/\(sid).jsonl", "{}")
        let sessions = home + "/.claude/sessions"
        T.write("\(sessions)/4242.json", #"{"pid": 4242, "sessionId": "\#(sid)"}"#)
        let s = ClaudeSession(pid: 4242, sessionId: sid, cwd: repo, name: "n", kind: "k", entrypoint: "e")
        return Rig(home: home, repo: repo, sessionsDir: sessions, projectsDir: projects, session: s)
    }

    private func engine(_ r: Rig, loggedIn: Bool, terminated: @escaping (pid_t) -> Void = { _ in }) -> (HandoffEngine, QPCRemoteTests.Fake) {
        let fake = QPCRemoteTests.Fake(version: QPCRemoteTests.bundled, loggedIn: loggedIn)
        let e = HandoffEngine(remote: QPCRemote(host: "q@qpc", run: fake.runner)!, home: r.home)
        e.sessionsDir = r.sessionsDir; e.projectsDir = r.projectsDir
        e.terminate = terminated
        e.isAlive = { _ in true }
        e.stopWait = 0.2
        return (e, fake)
    }

    func testNotLoggedInRefusesBeforeTouchingAnySession() {
        let r = rig()
        var signalled: [pid_t] = []
        let (e, fake) = engine(r, loggedIn: false) { signalled.append($0) }
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: [], existing: [])
        XCTAssertEqual(res.preflightError, QPCRemote.Failure.notLoggedIn.errorDescription)
        XCTAssertTrue(res.moved.isEmpty)
        XCTAssertTrue(signalled.isEmpty, "no session may be stopped when the preflight fails")
        XCTAssertNotEqual(GitOps.run(r.repo, ["rev-parse", "-q", "--verify", "refs/mo/\(r.session.sessionId)"]).status, 0,
                          "no snapshot ref either")
        XCTAssertTrue(res.hadFailure)
        XCTAssertFalse(fake.calls.contains { $0.args.contains("push") })
    }

    func testNothingInScopeNeverContactsQPC() {
        let r = rig()
        let (e, fake) = engine(r, loggedIn: false)
        let res = e.moveToQPC(scope: .cwdPrefix(r.home + "/elsewhere"), sessions: [r.session], warm: [], existing: [])
        XCTAssertEqual(res, MoveResult())
        XCTAssertTrue(fake.calls.isEmpty)
        XCTAssertFalse(res.hadFailure)
    }

    func testRuleSkipsNeverContactQPCOrStopAnything() {
        let r = rig()
        T.git(r.repo, "checkout", "-q", "--detach")
        var signalled: [pid_t] = []
        let (e, fake) = engine(r, loggedIn: true) { signalled.append($0) }
        let outside = ClaudeSession(pid: 1, sessionId: "o", cwd: "/opt", name: "o", kind: "k", entrypoint: "e")
        let res = e.moveToQPC(scope: .all, sessions: [r.session, outside], warm: [], existing: [])
        XCTAssertEqual(Set(res.skipped.map(\.reason)), [SkipReason.detachedHead.text, SkipReason.outsideHome.text])
        XCTAssertTrue(signalled.isEmpty)
        XCTAssertFalse(res.hadFailure)
        XCTAssertTrue(fake.calls.isEmpty, "rule skips never reach QPC")
    }

    func testRepoAlreadyOnQPCIsSkipped() {
        let r = rig()
        let (e, _) = engine(r, loggedIn: true)
        let rec = QPCSessionRecord(sessionId: "other", toplevel: r.repo, rel: "proj", subdir: "", cwd: r.repo, branch: "main",
                                   base: "a", snap: "b", slug: "proj-0000", rcName: "x", name: "x", movedAt: Date(), forkId: nil)
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: [], existing: [rec])
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.alreadyOnQPC.text])
    }

    func testWarmOnlySkipsColdRepos() {
        let r = rig()
        var signalled: [pid_t] = []
        let (e, _) = engine(r, loggedIn: true) { signalled.append($0) }
        let res = e.moveToQPC(scope: .warmOnly, sessions: [r.session], warm: [], existing: [])
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.notWarm.text])
        XCTAssertTrue(signalled.isEmpty)
    }

    func testPastDeadlineStopsNothing() {
        let r = rig()
        var signalled: [pid_t] = []
        let (e, _) = engine(r, loggedIn: true) { signalled.append($0) }
        let res = e.moveToQPC(scope: .all, deadline: Date().addingTimeInterval(-1), sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.pastDeadline.text])
        XCTAssertTrue(signalled.isEmpty)
    }

    func testNoTranscriptSkipsBeforeStopping() {
        let r = rig()
        try! FileManager.default.removeItem(atPath: r.projectsDir)
        var signalled: [pid_t] = []
        let (e, _) = engine(r, loggedIn: true) { signalled.append($0) }
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.noTranscript.text])
        XCTAssertTrue(signalled.isEmpty)
    }

    func testBringBackPreflightFailureChangesNothing() {
        let r = rig()
        let fake = QPCRemoteTests.Fake(version: QPCRemoteTests.bundled, loggedIn: true); fake.peerOnline = false
        let e = HandoffEngine(remote: QPCRemote(host: "q@qpc", run: fake.runner)!, home: r.home)
        let rec = QPCSessionRecord(sessionId: "s", toplevel: r.repo, rel: "proj", subdir: "", cwd: r.repo, branch: "main",
                                   base: "a", snap: "b", slug: "proj-0000", rcName: "x", name: "x", movedAt: Date(), forkId: nil)
        guard FileManager.default.isExecutableFile(atPath: QPCRemote.tailscalePath) else { return }
        let res = e.bringBack(scope: .all, records: [rec])
        XCTAssertNotNil(res.preflightError)
        XCTAssertTrue(res.restored.isEmpty)
    }

    // MARK: - Mac dies after adopt (issue: orphaned session)

    /// A QPC whose helper replies per command, and logs the order of everything that matters.
    final class ScriptedQPC {
        var events: [String] = []
        var sessions: [[String: Any]] = []
        var adoptReply: (status: Int32, output: String) = (0, #"{"ok": true, "started": true}"#)
        var retired: [String] = []
        lazy var runner: QPCRemote.Runner = { [self] path, args, _, stdin, _ in
            if path == QPCRemote.tailscalePath {
                return (0, #"{"BackendState": "Running", "Peer": {"x": {"HostName": "qpc", "DNSName": "qpc.ts.net.", "Online": true}}}"#)
            }
            guard path == "/usr/bin/ssh", let stdin,
                  let req = try? JSONSerialization.jsonObject(with: stdin) as? [String: Any],
                  let cmd = req["cmd"] as? String else { return (0, "") }
            events.append("ssh:" + cmd)
            switch cmd {
            case "ping":
                return (0, QPCRemoteTests.pingJSON.replacingOccurrences(of: "VER", with: QPCRemoteTests.bundled)
                    .replacingOccurrences(of: "LOGGED", with: "true"))
            case "adopt": return adoptReply
            case "list":
                let d = try! JSONSerialization.data(withJSONObject: ["ok": true, "sessions": sessions, "orphans": []])
                return (0, String(data: d, encoding: .utf8)!)
            case "retire":
                retired.append(req["sessionId"] as? String ?? "")
                return (1, #"{"ok": false, "error": "stop here"}"#)
            default: return (0, #"{"ok": true}"#)
            }
        }
    }

    private func qpcState(_ rec: QPCSessionRecord, status: String = "running", mac: Bool = true) -> [String: Any] {
        var d: [String: Any] = ["sessionId": rec.sessionId, "slug": rec.slug, "status": status, "rel": rec.rel,
                                "subdir": rec.subdir, "branch": rec.branch, "base": rec.base, "snap": rec.snap,
                                "rcName": rec.rcName, "startedAt": 1_700_000_000, "alive": true]
        if mac { d["macToplevel"] = rec.toplevel; d["macCwd"] = rec.cwd; d["name"] = rec.name }
        return d
    }

    private func record(_ r: Rig, sid: String = "11111111-2222-3333-4444-555555555555", pending: Bool? = nil) -> QPCSessionRecord {
        QPCSessionRecord(sessionId: sid, toplevel: r.repo, rel: "proj", subdir: "", cwd: r.repo, branch: "main",
                         base: String(repeating: "a", count: 40), snap: String(repeating: "b", count: 40),
                         slug: "proj-1111", rcName: "qpc · n", name: "n", movedAt: Date(timeIntervalSince1970: 1_700_000_000),
                         forkId: nil, pending: pending)
    }

    private func scriptedEngine(_ r: Rig, _ q: ScriptedQPC) -> (HandoffEngine, Recorded) {
        let e = HandoffEngine(remote: QPCRemote(host: "q@qpc", run: q.runner)!, home: r.home)
        e.sessionsDir = r.sessionsDir; e.projectsDir = r.projectsDir
        let rec = Recorded(q)
        e.hooks.recordAdded = { rec.added.append($0); q.events.append("record+" + (($0.pending == true) ? "pending" : "confirmed")) }
        e.hooks.recordRemoved = { rec.removed.append($0); q.events.append("record-") }
        return (e, rec)
    }
    final class Recorded {
        var added: [QPCSessionRecord] = [], removed: [String] = []
        init(_ q: ScriptedQPC) {}
    }

    func testPendingRecordIsWrittenBeforeAdoptAndClearedAfter() {
        let r = rig(), q = ScriptedQPC()
        let (e, rec) = scriptedEngine(r, q)
        XCTAssertEqual(e.startOnQPC(record(r)), .started)
        XCTAssertEqual(q.events, ["record+pending", "ssh:adopt", "record+confirmed"],
                       "the record must be saved before the adopt ssh goes out")
        XCTAssertEqual(rec.added.map { $0.pending }, [true, nil])
        XCTAssertTrue(rec.removed.isEmpty)
    }

    func testAdoptRefusedRemovesTheRecord() {
        let r = rig(), q = ScriptedQPC()
        q.adoptReply = (1, #"{"ok": false, "error": "repo not prepared: proj"}"#)
        let (e, rec) = scriptedEngine(r, q)
        guard case .refused(let why) = e.startOnQPC(record(r)) else { return XCTFail("expected refused") }
        XCTAssertTrue(why.contains("repo not prepared"))
        XCTAssertEqual(q.events, ["record+pending", "ssh:adopt", "record-"])
        XCTAssertEqual(rec.removed, ["11111111-2222-3333-4444-555555555555"])
    }

    func testAlreadyRunningRemovesTheRecord() {
        let r = rig(), q = ScriptedQPC()
        q.adoptReply = (0, #"{"ok": true, "alreadyRunning": true}"#)
        let (e, _) = scriptedEngine(r, q)
        guard case .refused = e.startOnQPC(record(r)) else { return XCTFail("expected refused") }
        XCTAssertEqual(q.events.last, "record-")
    }

    func testAdoptTimeoutKeepsThePendingRecord() {
        let r = rig(), q = ScriptedQPC()
        q.adoptReply = (-2, "[timed out after 30s]")
        let (e, rec) = scriptedEngine(r, q)
        guard case .unknown(let why) = e.startOnQPC(record(r)) else { return XCTFail("expected unknown") }
        XCTAssertTrue(why.contains("may be running there"))
        XCTAssertEqual(q.events, ["record+pending", "ssh:adopt"], "no clean-up when the outcome is unknown")
        XCTAssertTrue(rec.removed.isEmpty)
    }

    func testReconcileAdoptsUnknownQPCSessionsAndDropsUnknownPending() {
        let r = rig(), q = ScriptedQPC()
        let orphan = record(r, sid: "orphan-0000-1111-2222-333333333333")
        let ghost = record(r, sid: "ghost-00000-1111-2222-333333333333", pending: true)
        q.sessions = [qpcState(orphan)]
        let (e, rec) = scriptedEngine(r, q)
        let res = e.reconcile(scope: .cwdPrefix(r.home), records: [ghost])
        XCTAssertNil(res.error)
        XCTAssertEqual(res.adopted.map(\.sessionId), [orphan.sessionId])
        XCTAssertEqual(res.adopted.first?.toplevel, r.repo)
        XCTAssertEqual(res.adopted.first?.cwd, r.repo)
        XCTAssertEqual(res.adopted.first?.name, "n")
        XCTAssertNil(res.adopted.first?.pending)
        XCTAssertEqual(res.dropped.map(\.sessionId), [ghost.sessionId])
        XCTAssertEqual(res.records.map(\.sessionId), [orphan.sessionId])
        XCTAssertEqual(rec.added.map(\.sessionId), [orphan.sessionId])
        XCTAssertEqual(rec.removed, [ghost.sessionId])
    }

    func testReconcileConfirmsPendingRecordsQPCKnows() {
        let r = rig(), q = ScriptedQPC()
        let pend = record(r, pending: true)
        q.sessions = [qpcState(pend)]
        let (e, rec) = scriptedEngine(r, q)
        let res = e.reconcile(scope: .all, records: [pend])
        XCTAssertEqual(res.confirmed.map(\.sessionId), [pend.sessionId])
        XCTAssertNil(res.records.first?.pending)
        XCTAssertNil(rec.added.first?.pending)
        XCTAssertTrue(rec.removed.isEmpty)
    }

    func testReconcileRespectsTheScope() {
        let r = rig(), q = ScriptedQPC()
        let elsewhere = record(r, sid: "else-0000-1111-2222-333333333333")
        let inScope = record(r, sid: "mine-0000-1111-2222-333333333333")
        var outsideState = qpcState(elsewhere); outsideState["macCwd"] = "/Users/someone/real-work"
        outsideState["macToplevel"] = "/Users/someone/real-work"
        q.sessions = [outsideState, qpcState(inScope)]
        // An unrelated pending record QPC doesn't know must survive a scoped pass too.
        var unrelatedPending = record(r, sid: "unrel-0000-1111-2222-333333333333", pending: true)
        unrelatedPending = QPCSessionRecord(sessionId: unrelatedPending.sessionId, toplevel: "/Users/x/real", rel: "real", subdir: "",
                                            cwd: "/Users/x/real", branch: "main", base: "a", snap: "b", slug: "real-0000",
                                            rcName: "x", name: "x", movedAt: Date(), forkId: nil, pending: true)
        let (e, rec) = scriptedEngine(r, q)
        let res = e.reconcile(scope: .cwdPrefix(r.repo), records: [unrelatedPending])
        XCTAssertEqual(res.adopted.map(\.sessionId), [inScope.sessionId], "only the session inside the prefix is adopted")
        XCTAssertTrue(res.dropped.isEmpty, "a pending record outside the prefix is left alone")
        XCTAssertTrue(res.records.contains { $0.sessionId == unrelatedPending.sessionId })
        XCTAssertTrue(rec.removed.isEmpty)
    }

    func testReconcileSkipsRetiredAndOldHelperSessions() {
        let r = rig(), q = ScriptedQPC()
        q.sessions = [qpcState(record(r, sid: "ret-00000-1111-2222-333333333333"), status: "retired"),
                      qpcState(record(r, sid: "old-00000-1111-2222-333333333333"), mac: false)]
        let (e, _) = scriptedEngine(r, q)
        let res = e.reconcile(scope: .all, records: [])
        XCTAssertTrue(res.adopted.isEmpty)
        XCTAssertEqual(res.unadoptable, ["proj-1111"])
    }

    func testReconcileLeavesRecordsAloneWhenQPCIsUnreachable() {
        let r = rig()
        let e = HandoffEngine(remote: QPCRemote(host: "q@qpc", run: { _, _, _, _, _ in (255, "ssh: Connection refused") })!, home: r.home)
        let pend = record(r, pending: true)
        var removed = 0
        e.hooks.recordRemoved = { _ in removed += 1 }
        let res = e.reconcile(scope: .all, records: [pend])
        XCTAssertNotNil(res.error)
        XCTAssertEqual(res.records, [pend])
        XCTAssertEqual(removed, 0, "can't tell that QPC doesn't know it, so it stays")
    }

    func testBringBackReconcilesFirstSoLostSessionsAreSeen() {
        let r = rig(), q = ScriptedQPC()
        let lost = record(r, sid: "lost-0000-1111-2222-333333333333")
        let ghost = record(r, sid: "ghost-0000-1111-2222-333333333333", pending: true)
        q.sessions = [qpcState(lost)]
        let (e, rec) = scriptedEngine(r, q)
        let res = e.bringBack(scope: .cwdPrefix(r.home), records: [ghost])
        XCTAssertEqual(res.reconciled, ["n"])
        XCTAssertEqual(res.droppedPending, 1)
        XCTAssertEqual(rec.removed, [ghost.sessionId])
        let order = q.events.filter { $0.hasPrefix("ssh:") }
        XCTAssertEqual(order.prefix(2).map { $0 }, ["ssh:ping", "ssh:list"], "reconcile runs before anything is retired")
        // The adopted record was then handled like any other: here the Mac has no snapshot ref, so it is refused
        // before QPC is asked to stop anything.
        XCTAssertEqual(res.skipped.map(\.sessionId), [lost.sessionId])
        XCTAssertTrue(q.retired.isEmpty)
    }

    func testBringBackWithNothingInScopeAndNothingOnQPCDoesNothing() {
        let r = rig(), q = ScriptedQPC()
        let (e, _) = scriptedEngine(r, q)
        let res = e.bringBack(scope: .cwdPrefix(r.home), records: [])
        XCTAssertEqual(res, BringBackResult())
    }

    // MARK: - Busy sessions are waited for, never signalled

    /// A scripted status source plus a log that orders status reads against SIGTERMs.
    final class Activity {
        var reads = 0
        var log: [String] = []
        var terminated: [pid_t] = []
        var alive = true
        let script: (Int) -> Handoff.Readiness
        init(_ script: @escaping (Int) -> Handoff.Readiness) { self.script = script }
        func read() -> Handoff.Readiness { reads += 1; let r = script(reads); log.append("read:\(r)"); return r }
    }

    private func waitingEngine(_ r: Rig, _ a: Activity, budget: TimeInterval = 0.5) -> HandoffEngine {
        let (e, _) = engine(r, loggedIn: true) { pid in a.log.append("SIGTERM"); a.terminated.append(pid); a.alive = false }
        e.isAlive = { _ in a.alive }
        e.readiness = { _ in a.read() }
        e.idleWait = budget
        e.idlePoll = 0.02
        e.stopWait = 0.5
        return e
    }

    func testBusyThenIdleWaitsAndOnlySignalsOnceIdle() {
        let r = rig()
        let a = Activity { $0 <= 4 ? .busy : .idle }
        let e = waitingEngine(r, a, budget: 5)
        var noticed: [Int] = []
        e.hooks.waitingForIdle = { noticed.append($0) }
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertEqual(a.terminated, [4242], "signalled once, after the session went idle")
        let firstTerm = a.log.firstIndex(of: "SIGTERM")!
        XCTAssertFalse(a.log[..<firstTerm].filter { $0 == "read:idle" }.isEmpty)
        XCTAssertEqual(a.log[firstTerm - 1], "read:idle", "the read right before the SIGTERM said idle")
        XCTAssertTrue(a.log[..<firstTerm].contains("read:busy"), "it did see busy first")
        XCTAssertEqual(GitOps.run(r.repo, ["rev-parse", "-q", "--verify", "refs/mo/\(r.session.sessionId)"]).status, 0,
                       "past the stop: the snapshot ref exists")
        XCTAssertFalse(res.skipped.contains { $0.reason == SkipReason.busy.text })
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(noticed, [1], "one notification, with the count of non-idle sessions")
    }

    func testBusyForTheWholeBudgetIsSkippedAndNeverSignalled() {
        let r = rig()
        let a = Activity { _ in .busy }
        let e = waitingEngine(r, a, budget: 0.3)
        let t0 = Date()
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(t0), 0.3, "it waited the whole budget")
        XCTAssertTrue(a.terminated.isEmpty)
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.busy.text])
        XCTAssertEqual(res.skipped.first?.failed, false)
        XCTAssertFalse(res.hadFailure)
        XCTAssertNotEqual(GitOps.run(r.repo, ["rev-parse", "-q", "--verify", "refs/mo/\(r.session.sessionId)"]).status, 0,
                          "no snapshot: the session is untouched")
        XCTAssertTrue(res.moved.isEmpty)
    }

    func testWaitingForInputIsSkippedWithItsOwnReason() {
        let r = rig()
        let a = Activity { _ in .waiting }
        let e = waitingEngine(r, a, budget: 0.2)
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertTrue(a.terminated.isEmpty)
        XCTAssertEqual(res.skipped.map(\.reason), ["waiting for your input"])
    }

    func testWaitingThenApprovedThenIdleIsMoved() {
        let r = rig()
        let a = Activity { $0 <= 2 ? .waiting : ($0 <= 4 ? .busy : .idle) }
        let e = waitingEngine(r, a, budget: 5)
        _ = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertEqual(a.terminated, [4242])
        XCTAssertEqual(a.log[a.log.firstIndex(of: "SIGTERM")! - 1], "read:idle")
    }

    func testStatusFlippingBackToBusyBeforeTheSignalIsNotSignalled() {
        let r = rig()
        let a = Activity { $0 == 1 ? .idle : .busy }   // idle for the wait, busy at every later read
        let e = waitingEngine(r, a, budget: 0.3)
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertTrue(a.terminated.isEmpty, "never signalled")
        XCTAssertGreaterThan(a.reads, 1, "it re-read the status after the wait said idle")
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.busy.text])
        XCTAssertNotEqual(GitOps.run(r.repo, ["rev-parse", "-q", "--verify", "refs/mo/\(r.session.sessionId)"]).status, 0)
    }

    func testIdleSessionIsNotWaitedForOrNotified() {
        let r = rig()
        let a = Activity { _ in .idle }
        let e = waitingEngine(r, a)
        var noticed = 0
        e.hooks.waitingForIdle = { _ in noticed += 1 }
        _ = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(noticed, 0)
        XCTAssertEqual(a.terminated, [4242])
    }

    func testIdleSessionSharingARepoWithABusyOneIsSkippedToo() {
        let r = rig()
        let sid2 = "99999999-2222-3333-4444-555555555555"
        T.write("\(r.projectsDir)/\(Handoff.encodePath(r.repo))/\(sid2).jsonl", "{}")
        T.write("\(r.sessionsDir)/4343.json", #"{"pid": 4343, "sessionId": "\#(sid2)"}"#)
        let s2 = ClaudeSession(pid: 4343, sessionId: sid2, cwd: r.repo, name: "m", kind: "k", entrypoint: "e")
        let (e, _) = engine(r, loggedIn: true) { XCTFail("nothing may be signalled: \($0)") }
        e.readiness = { $0.pid == 4242 ? .idle : .busy }
        e.idleWait = 0.2; e.idlePoll = 0.02
        let res = e.moveToQPC(scope: .all, sessions: [r.session, s2], warm: ["proj"], existing: [])
        XCTAssertEqual(Set(res.skipped.map(\.reason)), [SkipReason.busy.text, SkipReason.siblingBusy.text])
    }

    // The fallback when a session file has no usable `status`: quiet transcript AND quiet status file.

    func testMissingStatusFallsBackToTranscriptQuiescence() {
        let now = Date()
        let old = now.addingTimeInterval(-30), fresh = now.addingTimeInterval(-2)
        for status in [nil, "", "thinking"] as [String?] {
            XCTAssertEqual(Handoff.readiness(status: status, statusFileModified: old, transcriptModified: old, now: now), .idle)
            XCTAssertEqual(Handoff.readiness(status: status, statusFileModified: old, transcriptModified: fresh, now: now), .busy)
            XCTAssertEqual(Handoff.readiness(status: status, statusFileModified: fresh, transcriptModified: old, now: now), .busy)
            XCTAssertEqual(Handoff.readiness(status: status, statusFileModified: nil, transcriptModified: old, now: now), .busy)
        }
        XCTAssertEqual(Handoff.readiness(status: "idle", statusFileModified: fresh, transcriptModified: fresh, now: now), .idle)
        XCTAssertEqual(Handoff.readiness(status: "busy", statusFileModified: old, transcriptModified: old, now: now), .busy)
        XCTAssertEqual(Handoff.readiness(status: "shell", statusFileModified: old, transcriptModified: old, now: now), .busy,
                       "a background shell is running; SIGTERM would kill it")
        XCTAssertEqual(Handoff.readiness(status: "waiting", statusFileModified: old, transcriptModified: old, now: now), .waiting)
    }

    func testReadinessReadsTheRealFilesAndFallsBackOnTheirMtimes() {
        let r = rig()
        let file = "\(r.sessionsDir)/4242.json", jsonl = "\(r.projectsDir)/\(Handoff.encodePath(r.repo))/\(r.session.sessionId).jsonl"
        func touch(_ p: String, ago: TimeInterval) {
            try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-ago)], ofItemAtPath: p)
        }
        func read() -> Handoff.Readiness { Handoff.readiness(of: r.session, sessionsDir: r.sessionsDir, projectsDir: r.projectsDir) }
        // no status in the file
        touch(file, ago: 60); touch(jsonl, ago: 60)
        XCTAssertEqual(read(), .idle)
        touch(jsonl, ago: 1)
        XCTAssertEqual(read(), .busy, "transcript written a second ago")
        touch(jsonl, ago: 60); touch(file, ago: 1)
        XCTAssertEqual(read(), .busy, "status file rewritten a second ago")
        // a real status wins over the mtimes
        T.write(file, #"{"pid": 4242, "sessionId": "\#(r.session.sessionId)", "status": "busy"}"#); touch(file, ago: 60)
        XCTAssertEqual(read(), .busy)
        T.write(file, #"{"pid": 4242, "sessionId": "\#(r.session.sessionId)", "status": "idle"}"#)
        XCTAssertEqual(read(), .idle)
        T.write(file, #"{"pid": 4242, "sessionId": "\#(r.session.sessionId)", "status": "waiting", "waitingFor": "permission prompt"}"#)
        XCTAssertEqual(read(), .waiting)
    }

    func testMissingStatusEndToEndWaitsForQuiescence() {
        let r = rig()
        let file = "\(r.sessionsDir)/4242.json", jsonl = "\(r.projectsDir)/\(Handoff.encodePath(r.repo))/\(r.session.sessionId).jsonl"
        try! FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-60)], ofItemAtPath: file)
        try! FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: jsonl)   // written just now
        var signalled: [pid_t] = []
        let (e, _) = engine(r, loggedIn: true) { signalled.append($0) }
        e.idleWait = 0.3; e.idlePoll = 0.02       // real readiness reader; transcript stays fresh
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertTrue(signalled.isEmpty)
        XCTAssertEqual(res.skipped.map(\.reason), [SkipReason.busy.text])
    }

    func testStillRunningWordingSaysNothingWasMoved() {
        let r = rig()
        let a = Activity { _ in .idle }
        let (e, _) = engine(r, loggedIn: true) { _ in }   // SIGTERM that the process ignores
        e.isAlive = { _ in true }
        e.readiness = { _ in a.read() }
        e.idlePoll = 0.02
        let res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: [])
        XCTAssertEqual(res.skipped.map(\.reason),
                       ["didn't stop after being asked; nothing was moved, the session is still yours on the Mac"])
        XCTAssertFalse(res.hadFailure)
    }

    // MARK: - Nothing is stopped until the repo has been read (pre-stop snapshot)

    private func runMove(_ e: HandoffEngine, _ r: Rig) -> MoveResult {
        final class Box: @unchecked Sendable { var res = MoveResult() }
        let box = Box(), exp = expectation(description: "move")
        // Off the main thread: the engine's record hooks hop to it, and wait() pumps it.
        DispatchQueue.global().async { box.res = e.moveToQPC(scope: .all, sessions: [r.session], warm: ["proj"], existing: []); exp.fulfill() }
        wait(for: [exp], timeout: 60)
        return box.res
    }

    private func movingEngine(_ r: Rig, terminated: @escaping (pid_t) -> Void) -> HandoffEngine {
        final class Alive: @unchecked Sendable { var v = true }
        let alive = Alive()
        let (e, _) = engine(r, loggedIn: true) { alive.v = false; terminated($0) }
        e.isAlive = { _ in alive.v }
        e.readiness = { _ in .idle }
        e.adoptConfirmWait = 0
        e.pusher = { _, _, _, _ in }
        return e
    }

    private func refValue(_ r: Rig) -> String? {
        let x = GitOps.run(r.repo, ["rev-parse", "-q", "--verify", "refs/mo/\(r.session.sessionId)"])
        return x.status == 0 ? x.out : nil
    }

    func testS1FailureStopsNothingAndSkipsWithTheGitError() {
        let r = rig()
        var signalled: [pid_t] = []
        let e = movingEngine(r) { signalled.append($0) }
        var calls = 0
        e.snapshotter = { _ in
            calls += 1
            throw GitOps.Failure(message: "git add: error: read error while indexing .claude/ARCHITECTURE.md: Operation timed out\nerror: unable to index\nfatal: updating files failed")
        }
        let res = runMove(e, r)
        XCTAssertTrue(signalled.isEmpty, "the session must not be stopped")
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(res.skipped.map(\.reason), [
            "couldn't read the repo, so nothing was stopped: git add: error: read error while indexing .claude/ARCHITECTURE.md: Operation timed out"
                + "; files may be online-only in Google Drive. Make them available offline, or keep the repo on local disk."])
        XCTAssertEqual(res.skipped.first?.failed, false)
        XCTAssertFalse(res.hadFailure)
        XCTAssertTrue(res.moved.isEmpty)
        XCTAssertNil(refValue(r))
    }

    func testS1FailureWithoutATimeoutHasNoDriveHint() {
        let r = rig()
        let e = movingEngine(r) { XCTFail("must not signal \($0)") }
        e.snapshotter = { _ in throw GitOps.Failure(message: "git add: error: open(\"secret.txt\"): Permission denied\nfatal: adding files failed") }
        let res = runMove(e, r)
        XCTAssertEqual(res.skipped.map(\.reason),
                       ["couldn't read the repo, so nothing was stopped: git add: error: open(\"secret.txt\"): Permission denied"])
    }

    func testS1OkS2FailsMovesUsingS1WithANote() {
        let r = rig()
        var signalled: [pid_t] = []
        let e = movingEngine(r) { signalled.append($0) }
        var calls = 0
        var s1: GitOps.Snapshot?
        e.snapshotter = { repo in
            calls += 1
            if calls == 1 { let s = try GitOps.snapshotWithTree(repo); s1 = s; return s }
            throw GitOps.Failure(message: "git add: error: read error: Operation timed out\nfatal: x")
        }
        let res = runMove(e, r)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(signalled, [4242], "stopped only after S1 succeeded")
        XCTAssertEqual(res.moved.count, 1)
        XCTAssertEqual(res.moved.first?.note, "used the pre-stop snapshot; the post-stop one failed: git add: error: read error: Operation timed out")
        XCTAssertTrue(res.skipped.isEmpty)
        XCTAssertEqual(refValue(r), s1?.commit, "refs/mo/<sid> holds S1")
        let body = HandoffSummary.move(res).body
        XCTAssertTrue(body.contains("used the pre-stop snapshot; the post-stop one failed"), body)
    }

    func testS2IsUsedWhenItSucceedsEvenIfTheTreeDiffers() {
        let r = rig()
        let e = movingEngine(r) { _ in }
        var calls = 0
        var trees: [String] = [], commits: [String] = []
        e.snapshotter = { repo in
            calls += 1
            if calls == 2 { T.write(repo + "/typed-after-idle.txt", "late") }   // the worktree moved on
            let s = try GitOps.snapshotWithTree(repo)
            trees.append(s.tree); commits.append(s.commit)
            return s
        }
        let res = runMove(e, r)
        XCTAssertEqual(calls, 2)
        XCTAssertNotEqual(trees[0], trees[1], "the trees differ")
        XCTAssertEqual(refValue(r), commits[1], "S2 wins")
        XCTAssertNil(res.moved.first?.note)
        XCTAssertEqual(res.moved.count, 1)
    }

    func testS2WithTheSameTreeAlsoJustWorks() {
        let r = rig()
        let e = movingEngine(r) { _ in }
        var commits: [String] = []
        e.snapshotter = { let s = try GitOps.snapshotWithTree($0); commits.append(s.commit); return s }
        let res = runMove(e, r)
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(refValue(r), commits[1])
        XCTAssertEqual(res.moved.count, 1)
    }

    func testS1RunsAfterTheIdleWaitAndBeforeTheSignal() {
        let r = rig()
        var log: [String] = []
        let e = movingEngine(r) { _ in log.append("SIGTERM") }
        e.snapshotter = { log.append("snapshot"); return try GitOps.snapshotWithTree($0) }
        _ = runMove(e, r)
        XCTAssertEqual(log, ["snapshot", "SIGTERM", "snapshot"])
    }

    // MARK: - Online-only (dataless) files

    func testDatalessFilesSkipTheRepoBeforeAnythingElse() {
        let r = rig()
        var signalled: [pid_t] = []
        let e = movingEngine(r) { signalled.append($0) }
        e.cloudStorageRoot = r.home            // pretend the test home is the Google Drive mount
        var scanned: [String] = []
        e.datalessScan = { scanned.append($0); return .dataless(count: 3, first: ".claude/ARCHITECTURE.md") }
        e.snapshotter = { _ in XCTFail("no snapshot when files are online-only"); throw GitOps.Failure(message: "x") }
        let res = runMove(e, r)
        XCTAssertEqual(scanned.map(Handoff.resolved), [Handoff.resolved(r.repo)])
        XCTAssertTrue(signalled.isEmpty)
        XCTAssertEqual(res.skipped.map(\.reason), [
            "3 file(s) are online-only in Google Drive (e.g. .claude/ARCHITECTURE.md); make the repo available offline first. Nothing was stopped."])
        XCTAssertFalse(res.hadFailure)
        XCTAssertNil(refValue(r))
    }

    func testDatalessListingThatFailsFallsThroughToTheSnapshotGuard() {
        let r = rig()
        let e = movingEngine(r) { _ in }
        e.cloudStorageRoot = r.home
        e.datalessScan = { _ in .unknown("[timed out after 30s]") }
        let res = runMove(e, r)
        XCTAssertEqual(res.moved.count, 1, "an unknown scan doesn't block; Fix 1 still protects")
    }

    func testReposOutsideCloudStorageAreNotScanned() {
        let r = rig()
        let e = movingEngine(r) { _ in }
        e.cloudStorageRoot = r.home + "/Library/CloudStorage"
        e.datalessScan = { _ in XCTFail("not under CloudStorage"); return .clean }
        XCTAssertEqual(runMove(e, r).moved.count, 1)
    }

    func testDatalessFlagCheck() {
        XCTAssertTrue(Dataless.isDataless(0x4000_0000))
        XCTAssertTrue(Dataless.isDataless(0x4000_0000 | 0x20))
        XCTAssertFalse(Dataless.isDataless(0x20))
        XCTAssertFalse(Dataless.isDataless(0))
        XCTAssertFalse(Dataless.isDataless(nil))
        let dir = T.tempDir("dl"); T.write(dir + "/f", "x")
        XCTAssertFalse(Dataless.isDataless(Dataless.lstatFlags(dir + "/f")), "an ordinary file is not dataless")
        XCTAssertNil(Dataless.lstatFlags(dir + "/missing"))
    }

    func testDatalessScanListsTrackedAndUntrackedButNotIgnoredAndUsesTheInjectedStat() {
        let repo = T.tempDir("dlscan") + "/repo"
        T.initRepo(repo)
        T.write(repo + "/tracked.txt", "1"); T.write(repo + "/dir/also tracked.txt", "1")
        T.write(repo + "/.gitignore", "ignored.txt\n")
        T.git(repo, "add", "-A"); T.git(repo, "commit", "-qm", "i")
        T.write(repo + "/untracked.txt", "2"); T.write(repo + "/ignored.txt", "3")
        var statted: [String] = []
        let flags: Dataless.Flags = { p in
            statted.append((p as NSString).lastPathComponent)
            return ["untracked.txt", "also tracked.txt", "ignored.txt"].contains((p as NSString).lastPathComponent) ? 0x4000_0000 : 0
        }
        let r = Dataless.scan(repo: repo, flags: flags)
        guard case .dataless(let n, let first) = r else { return XCTFail("\(r)") }
        XCTAssertEqual(n, 2, "ignored files are not looked at")
        XCTAssertTrue(["dir/also tracked.txt", "untracked.txt"].contains(first), first)
        XCTAssertFalse(statted.contains("ignored.txt"))
        XCTAssertEqual(Dataless.scan(repo: repo, flags: { _ in 0 }), .clean)
        XCTAssertEqual(Dataless.find(paths: ["a", "b"], root: "/r", flags: { $0 == "/r/b" ? 0x4000_0000 : nil }), ["b"])
        guard case .unknown = Dataless.scan(repo: T.tempDir("notarepo"), flags: { _ in 0 }) else { return XCTFail("expected unknown") }
    }

    func testCloudStoragePrefixCheckResolvesSymlinks() {
        let base = T.tempDir("cs")
        T.write(base + "/Library/CloudStorage/GoogleDrive-x/My Drive/repo/f", "x")
        try! FileManager.default.createSymbolicLink(atPath: base + "/Code", withDestinationPath: base + "/Library/CloudStorage/GoogleDrive-x/My Drive")
        let root = base + "/Library/CloudStorage"
        XCTAssertTrue(Dataless.isUnderCloudStorage(base + "/Library/CloudStorage/GoogleDrive-x/My Drive/repo", root: root))
        XCTAssertTrue(Dataless.isUnderCloudStorage(base + "/Code/repo", root: root), "~/Code is a symlink into Drive")
        XCTAssertFalse(Dataless.isUnderCloudStorage(base + "/elsewhere", root: root))
        XCTAssertFalse(Dataless.isUnderCloudStorage(base + "/Library/CloudStorageX/a", root: root))
    }

    /// Read-only survey of a real folder, gated by MO_DATALESS_SURVEY=<path>. readdir + lstat only:
    /// nothing is opened or read (so nothing is downloaded), and git is not run.
    func testSurveyDatalessOnARealFolder() throws {
        guard let root = ProcessInfo.processInfo.environment["MO_DATALESS_SURVEY"] else { throw XCTSkip("MO_DATALESS_SURVEY not set") }
        var files = 0, dataless = 0, inGit = 0, datalessInGit = 0, datalessDirs = 0
        var examples: [String] = []
        var stack = [root]
        while let dir = stack.popLast() {
            guard let d = opendir(dir) else { continue }
            while let e = readdir(d) {
                let name = withUnsafePointer(to: &e.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                if name == "." || name == ".." { continue }
                let path = dir + "/" + name
                var st = stat()
                guard lstat(path, &st) == 0 else { continue }
                let isDL = Dataless.isDataless(st.st_flags)
                let git = path.hasPrefix(root + "/.git/")
                if (st.st_mode & S_IFMT) == S_IFDIR {
                    if isDL { datalessDirs += 1 }
                    stack.append(path)
                } else {
                    files += 1; if git { inGit += 1 }
                    if isDL {
                        dataless += 1; if git { datalessInGit += 1 }
                        if examples.count < 10 { examples.append(String(path.dropFirst(root.count + 1))) }
                    }
                }
            }
            closedir(d)
        }
        let report = "SURVEY \(root)\nfiles=\(files) dataless=\(dataless) (in .git: \(datalessInGit) of \(inGit)) datalessDirs=\(datalessDirs)\nexamples: \(examples)\n"
        print(report)
        try? report.write(toFile: NSTemporaryDirectory() + "mo-dataless-survey.txt", atomically: true, encoding: .utf8)
    }
}
