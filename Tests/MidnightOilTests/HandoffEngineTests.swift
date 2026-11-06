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
}
