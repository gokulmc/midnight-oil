import XCTest
@testable import MidnightOil

/// The snapshot / apply / return recipes end to end, with a local repo standing in for QPC
/// and the real scripts/qpc/mo-remote doing the QPC half.
final class GitRecipeTests: XCTestCase {
    let sid = "11111111-2222-3333-4444-555555555555"

    struct World {
        let root: String, mac: String, qpc: String, moRoot: String
        let head: String, snap: String
    }

    /// Mac repo with every kind of change, snapshotted, pushed to the "QPC" clone and applied there.
    private func handoff(file: StaticString = #filePath, line: UInt = #line) throws -> World {
        let root = T.tempDir("recipe")
        let mac = root + "/mac/proj", moRoot = root + "/mo", qpc = moRoot + "/proj"
        T.initRepo(mac)
        T.write(mac + "/a.txt", "a1\n"); T.write(mac + "/b.txt", "b1\n"); T.write(mac + "/d.txt", "d-content-for-rename\n")
        T.write(mac + "/keep.txt", "keep\n"); T.write(mac + "/sub/s.txt", "s1\n"); T.write(mac + "/gone/x.txt", "x\n")
        T.write(mac + "/.gitignore", ".env\n")
        T.git(mac, "add", "-A"); T.git(mac, "commit", "-qm", "init")
        let head = T.git(mac, "rev-parse", "HEAD")

        // QPC's clone, as `prepare` would have made it.
        try FileManager.default.createDirectory(atPath: moRoot, withIntermediateDirectories: true)
        T.git(root, "clone", "-q", mac, qpc)
        T.git(qpc, "config", "user.name", "mo"); T.git(qpc, "config", "user.email", "mo@qpc")

        // Every kind of Mac-side change.
        T.write(mac + "/a.txt", "a2 modified\n")                                   // modify
        try FileManager.default.removeItem(atPath: mac + "/b.txt")                 // delete
        try FileManager.default.moveItem(atPath: mac + "/d.txt", toPath: mac + "/e.txt")   // rename
        T.write(mac + "/untracked.txt", "u\n")                                     // untracked
        T.write(mac + "/sub/s.txt", "s2 in subdir\n")                              // subdir edit
        T.write(mac + "/sub/new.txt", "new in subdir\n")                           // subdir add
        try FileManager.default.removeItem(atPath: mac + "/gone")                  // delete a dir
        T.write(mac + "/.env", "SECRET\n")                                         // ignored: never in a snapshot

        let snap = try GitOps.snapshot(mac)
        try GitOps.setRef(mac, "refs/mo/\(sid)", snap)
        XCTAssertEqual(GitOps.headSHA(mac), head, "snapshotting must not move HEAD", file: file, line: line)
        XCTAssertEqual(T.git(mac, "diff", "--cached", "--name-only"), "", "…or touch the real index", file: file, line: line)

        try GitOps.ensureRemote(mac, url: qpc)
        try GitOps.push(mac, head: head, snap: snap, sessionIds: [sid])
        let applied = T.moRemote(["cmd": "apply", "rel": "proj", "branch": "main", "base": head, "snap": snap], moRoot: moRoot)
        XCTAssertEqual(applied["ok"] as? Bool, true, "\(applied)", file: file, line: line)
        return World(root: root, mac: mac, qpc: qpc, moRoot: moRoot, head: head, snap: snap)
    }

    func testSnapshotApplyReproducesTheMacWorktree() throws {
        let w = try handoff()
        var mac = T.files(w.mac); mac[".env"] = nil          // ignored files travel by rsync, not git
        XCTAssertEqual(T.files(w.qpc), mac)
        XCTAssertEqual(T.status(w.qpc), T.status(w.mac), "same uncommitted state on both sides")
        XCTAssertEqual(T.git(w.qpc, "rev-parse", "HEAD"), w.head, "QPC sits on the Mac's base commit")
        XCTAssertFalse(T.status(w.qpc).isEmpty)
        // idempotent for a second session in the same repo
        let again = T.moRemote(["cmd": "apply", "rel": "proj", "branch": "main", "base": w.head, "snap": w.snap], moRoot: w.moRoot)
        XCTAssertEqual(again["result"] as? String, "already-applied")
    }

    func testApplyRefusesADirtyQPCWorktree() throws {
        let root = T.tempDir("dirty")
        let mac = root + "/mac", moRoot = root + "/mo", qpc = moRoot + "/proj"
        T.initRepo(mac); T.write(mac + "/a", "1"); T.git(mac, "add", "-A"); T.git(mac, "commit", "-qm", "i")
        try FileManager.default.createDirectory(atPath: moRoot, withIntermediateDirectories: true)
        T.git(root, "clone", "-q", mac, qpc)
        T.write(qpc + "/stray", "someone's work")
        let head = T.git(mac, "rev-parse", "HEAD")
        let r = T.moRemote(["cmd": "apply", "rel": "proj", "branch": "main", "base": head, "snap": head], moRoot: moRoot)
        XCTAssertEqual(r["ok"] as? Bool, false)
        XCTAssertTrue((r["error"] as? String ?? "").contains("dirty"))
        XCTAssertEqual(T.read(qpc + "/stray"), "someone's work")
    }

    func testReturnTripRestoresCommitsAndUncommittedWork() throws {
        let w = try handoff()
        let macBefore = T.files(w.mac)

        // Work on QPC: a real commit, then uncommitted edits, a new file and a deletion.
        T.write(w.qpc + "/committed.txt", "from qpc commit\n")
        T.git(w.qpc, "add", "committed.txt"); T.git(w.qpc, "commit", "-qm", "qpc work")
        T.write(w.qpc + "/sub/s.txt", "s3 edited on qpc\n")
        T.write(w.qpc + "/q-new.txt", "q\n")
        try FileManager.default.removeItem(atPath: w.qpc + "/keep.txt")
        let back = T.moRemote(["cmd": "snapshot", "rel": "proj", "sessionId": sid], moRoot: w.moRoot)
        XCTAssertEqual(back["ok"] as? Bool, true, "\(back)")

        try GitOps.macPrecheck(w.mac, sid: sid, branch: "main")
        let out = try GitOps.returnToMac(w.mac, sid: sid, branch: "main", backSid: sid)

        XCTAssertEqual(GitOps.headSHA(w.mac), T.git(w.qpc, "rev-parse", "HEAD"), "branch fast-forwarded to QPC's commit")
        XCTAssertEqual(out.head, GitOps.headSHA(w.mac))
        XCTAssertEqual(T.files(w.mac).filter { $0.key != ".env" }, T.files(w.qpc))
        XCTAssertEqual(T.status(w.mac), T.status(w.qpc), "QPC's uncommitted work shows as ordinary Mac changes")
        XCTAssertEqual(T.read(w.mac + "/committed.txt"), "from qpc commit\n")
        XCTAssertNil(T.read(w.mac + "/keep.txt"))
        XCTAssertEqual(T.read(w.mac + "/.env"), "SECRET\n", "ignored files are left alone by git")
        // the pre-return Mac state stays recoverable
        let pre = T.git(w.mac, "rev-parse", "refs/mo/\(sid)-premac^{tree}")
        XCTAssertEqual(pre, T.git(w.mac, "rev-parse", "refs/mo/\(sid)^{tree}"))
        XCTAssertNotEqual(macBefore, T.files(w.mac))
        GitOps.cleanupRefs(w.mac, sid: sid)
        XCTAssertNotEqual(GitOps.run(w.mac, ["rev-parse", "-q", "--verify", "refs/mo/\(sid)"]).status, 0)
        XCTAssertEqual(GitOps.run(w.mac, ["rev-parse", "-q", "--verify", "refs/mo/\(sid)-premac"]).status, 0, "premac is kept")
    }

    func testReturnWithNoChangesOnQPCRestoresTheOriginalMacState() throws {
        let w = try handoff()
        _ = T.moRemote(["cmd": "snapshot", "rel": "proj", "sessionId": sid], moRoot: w.moRoot)
        let before = T.files(w.mac), statusBefore = T.status(w.mac)
        _ = try GitOps.returnToMac(w.mac, sid: sid, branch: "main", backSid: sid)
        XCTAssertEqual(T.files(w.mac), before)
        XCTAssertEqual(T.status(w.mac), statusBefore)
        XCTAssertEqual(GitOps.headSHA(w.mac), w.head)
    }

    func testMacChangedSinceHandoffIsRefusedAndNothingIsTouched() throws {
        let w = try handoff()
        T.write(w.qpc + "/qpc-edit.txt", "q\n")
        _ = T.moRemote(["cmd": "snapshot", "rel": "proj", "sessionId": sid], moRoot: w.moRoot)

        T.write(w.mac + "/a.txt", "edited on the Mac after the handoff\n")
        let before = T.files(w.mac), statusBefore = T.status(w.mac), head = GitOps.headSHA(w.mac)
        XCTAssertThrowsError(try GitOps.macPrecheck(w.mac, sid: sid, branch: "main")) {
            XCTAssertEqual($0 as? GitOps.ReturnError, .macChanged)
            XCTAssertEqual($0.localizedDescription, "Mac changed since handoff")
        }
        XCTAssertThrowsError(try GitOps.returnToMac(w.mac, sid: sid, branch: "main", backSid: sid)) {
            XCTAssertEqual($0 as? GitOps.ReturnError, .macChanged)
        }
        XCTAssertEqual(T.files(w.mac), before)
        XCTAssertEqual(T.status(w.mac), statusBefore)
        XCTAssertEqual(GitOps.headSHA(w.mac), head)
        XCTAssertNotEqual(GitOps.run(w.mac, ["rev-parse", "-q", "--verify", "refs/mo/\(sid)-premac"]).status, 0,
                          "refused before the safety ref was needed")
    }

    func testReturnRefusesWrongBranchAndNonFastForward() throws {
        let w = try handoff()
        _ = T.moRemote(["cmd": "snapshot", "rel": "proj", "sessionId": sid], moRoot: w.moRoot)

        // Mac committed the snapshot content itself after the handoff: tree matches, but HEAD isn't an ancestor of QPC's.
        T.git(w.mac, "add", "-A"); T.git(w.mac, "commit", "-qm", "mac moved on")
        XCTAssertThrowsError(try GitOps.returnToMac(w.mac, sid: sid, branch: "main", backSid: sid)) {
            XCTAssertEqual($0 as? GitOps.ReturnError, .notFastForward("main"))
        }
        T.git(w.mac, "checkout", "-q", "-b", "other")
        XCTAssertThrowsError(try GitOps.macPrecheck(w.mac, sid: sid, branch: "main")) {
            XCTAssertEqual($0 as? GitOps.ReturnError, .notOnBranch("main"))
        }
    }

    func testSubdirectoryCwdLayoutMapsToTheSameRepo() throws {
        let w = try handoff()
        let home = w.root
        let l = Handoff.layout(cwd: w.mac + "/sub", toplevel: w.mac, home: home)
        XCTAssertEqual(l?.rel, "mac/proj")
        XCTAssertEqual(l?.subdir, "sub")
        XCTAssertEqual(GitOps.toplevel(of: w.mac + "/sub").map(Handoff.resolved), Handoff.resolved(w.mac))
    }

    func testGitURLsSurviveSpacesLikeMyDrive() throws {
        // A real clone/push through a path with a space proves the quoting end to end.
        let root = T.tempDir("space")
        let src = root + "/My Drive/proj", dst = root + "/mo/My Drive/proj"
        T.initRepo(src); T.write(src + "/a", "1"); T.git(src, "add", "-A"); T.git(src, "commit", "-qm", "i")
        try FileManager.default.createDirectory(atPath: root + "/mo/My Drive", withIntermediateDirectories: true)
        T.git(root, "clone", "-q", src, dst)
        let snap = try GitOps.snapshot(src)
        try GitOps.ensureRemote(src, url: dst)
        try GitOps.push(src, head: GitOps.headSHA(src)!, snap: snap, sessionIds: [sid])
        XCTAssertEqual(T.git(dst, "rev-parse", "refs/mo/\(sid)"), snap)
        XCTAssertEqual(T.git(dst, "for-each-ref", "--format=%(refname)", "refs/heads"), "refs/heads/main", "pushes touch refs/mo/* only")
    }
}
