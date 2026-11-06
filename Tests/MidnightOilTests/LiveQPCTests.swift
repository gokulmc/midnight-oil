import XCTest
@testable import MidnightOil

/// Talks to the real QPC. Skipped unless MO_LIVE_QPC=1. Everything lives under
/// ~/mo/mo-spike2-live on QPC and ~/mo-spike2 here, and is cleaned up afterwards.
/// No Claude session is ever started or stopped.
final class LiveQPCTests: XCTestCase {
    func testRoundTripPlumbingAgainstRealQPC() throws {
        guard ProcessInfo.processInfo.environment["MO_LIVE_QPC"] == "1" else { throw XCTSkip("set MO_LIVE_QPC=1") }
        let remote = QPCRemote(host: "q@qpc")!
        // Fixed throwaway paths only; runs before and after so a failed run can't poison the next.
        let wipe = "rm -rf ~/mo/mo-spike2 ~/.claude/projects/-home-q-mo-mo-spike2-live-space-app ~/mo/staging/99999999-* ~/mo/state/99999999-*"
        func clean() { _ = SleepHold.shell("/usr/bin/ssh", QPCRemote.sshOptions + ["q@qpc", wipe], timeout: 30) }
        clean()
        defer { clean() }

        // 1. helper install/update + ping + the login refusal
        let ping = try remote.pingInstalling()
        XCTAssertEqual(ping.version, QPCRemote.bundledVersion(QPCRemote.bundledScript()))
        print("LIVE ping:", ping)
        do { _ = try remote.preflight(); print("LIVE preflight: ok (claude is logged in now)") }
        catch { print("LIVE preflight refused:", error.localizedDescription) }

        // 2. a repo whose path has a space, like "My Drive"
        let home = NSHomeDirectory()
        let rel = "mo-spike2/live space/app"
        let mac = home + "/" + rel
        try? FileManager.default.removeItem(atPath: home + "/mo-spike2/live space")
        defer { try? FileManager.default.removeItem(atPath: home + "/mo-spike2/live space") }
        T.initRepo(mac)
        T.write(mac + "/a.txt", "a1\n"); T.write(mac + "/.gitignore", ".env\ncache/\nnode_modules/\n")
        T.git(mac, "add", "-A"); T.git(mac, "commit", "-qm", "init")
        let r1 = try remote.prepare(rel: rel, originURL: nil, branch: "main")
        XCTAssertTrue(r1.created)
        XCTAssertFalse(try remote.prepare(rel: rel, originURL: nil, branch: "main").created)

        // 3. snapshot → git push over ssh:// with a space in the path
        T.write(mac + "/a.txt", "a2\n"); T.write(mac + "/untracked.txt", "u\n")
        let sid = "99999999-aaaa-bbbb-cccc-000000000001"
        let head = GitOps.headSHA(mac)!
        let snap = try GitOps.snapshot(mac)
        try GitOps.setRef(mac, "refs/mo/\(sid)", snap)
        try GitOps.ensureRemote(mac, url: remote.gitURL(moRoot: ping.moRoot, rel: rel))
        try GitOps.push(mac, head: head, snap: snap, sessionIds: [sid])

        // 4. ignored files by rsync (a file and a directory entry)
        T.write(mac + "/.env", "SECRET=1\n"); T.write(mac + "/cache/x.dat", "cached\n"); T.write(mac + "/node_modules/m.js", "m")
        let ig = try IgnoredFilter.list(repo: mac)
        XCTAssertEqual(Set(ig.kept.map(\.path)), [".env", "cache/"])
        try remote.pushFiles(ig.kept.map(\.path), from: mac, toDir: ping.staging + "/" + sid)

        // 5. transcript copy into the QPC-encoded dir
        let tdir = T.tempDir("live-transcript")
        T.write(tdir + "/\(sid).jsonl", "{}\n"); T.write(tdir + "/\(sid)/tool-results/r.txt", "r")
        let qcwd = Handoff.qpcCwd(moRoot: ping.moRoot, rel: rel, subdir: "")
        let enc = ping.projects + "/" + Handoff.encodePath(qcwd)
        try remote.push(paths: [tdir + "/\(sid).jsonl", tdir + "/\(sid)"], toDir: enc)

        // 6. adopt (real claude; may fail to start if not logged in — that path is part of the test)
        let slug = "live-test-0001"
        let a = try remote.adopt(rel: rel, subdir: "", branch: "main", base: head, snap: snap, sessionId: sid,
                                 slug: slug, rcName: "qpc · live test",
                                 macToplevel: "/Users/nobody/live-test", macCwd: "/Users/nobody/live-test", name: "live test")
        XCTAssertEqual(a.started, true)
        var st = try remote.state(sessionId: sid)
        for _ in 0..<20 where st.status == "starting" { Thread.sleep(forTimeInterval: 2); st = try remote.state(sessionId: sid) }
        print("LIVE adopt state:", st)

        // 7. return: retire → ignored list → git return → files + transcripts back
        let ret = try remote.retire(sessionId: sid)
        XCTAssertEqual(ret.branch, "main")
        let before = T.files(mac)
        let out = try GitOps.returnToMac(mac, sid: sid, branch: "main", backSid: sid)
        print("LIVE return:", out)
        XCTAssertEqual(T.files(mac), before, "nothing changed on QPC, so nothing changes here")
        let back = try remote.ignored(rel: rel)
        XCTAssertEqual(Set(back.files), [".env", "cache/"])
        try remote.pullFiles(back.files, fromDir: ping.moRoot + "/" + rel, to: mac)
        try remote.pull(remotePaths: [enc + "/\(sid).jsonl", enc + "/\(sid)"], toDir: tdir + "/back")
        XCTAssertEqual(T.read(tdir + "/back/\(sid)/tool-results/r.txt"), "r")
        let listed = try remote.list()
        XCTAssertTrue(listed.sessions.contains { $0.sessionId == sid })
        try remote.forget(sessionId: sid)
        XCTAssertFalse(try remote.list().sessions.contains { $0.sessionId == sid })

    }
}
