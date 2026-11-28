import XCTest
@testable import MidnightOil

final class PureLogicTests: XCTestCase {
    // MARK: encoding / naming

    func testEncodePathDriveCase() {
        let p = "/Users/gokulmc/Library/CloudStorage/GoogleDrive-mcgokul123@gmail.com/My Drive/Code/x"
        XCTAssertEqual(Handoff.encodePath(p),
                       "-Users-gokulmc-Library-CloudStorage-GoogleDrive-mcgokul123-gmail-com-My-Drive-Code-x")
        XCTAssertEqual(Handoff.encodePath("/home/q/mo/a b/c"), "-home-q-mo-a-b-c")
        XCTAssertEqual(Handoff.encodePath("/x/\u{1F600}"), "-x---", "astral = two UTF-16 units, as in JS")
        XCTAssertEqual(Handoff.encodePath("é"), "-")
    }

    func testSlug() {
        XCTAssertEqual(Handoff.slug(repoBase: "Midnight Oil", sessionId: "f49a506c-767c"), "midnight-oil-f49a")
        XCTAssertEqual(Handoff.slug(repoBase: "--weird__Name!!", sessionId: "ABCD1234"), "weird-name-abcd")
        XCTAssertEqual(Handoff.slug(repoBase: "!!!", sessionId: "0123"), "repo-0123")
        let long = Handoff.slug(repoBase: String(repeating: "a", count: 90), sessionId: "ffff-ffff")
        XCTAssertLessThanOrEqual(long.count, 40)
        for s in [long, Handoff.slug(repoBase: "ünï", sessionId: "-")] {
            XCTAssertTrue(Handoff.isValidSlug(s), s)
        }
        XCTAssertNotEqual(Handoff.slug(repoBase: "x", sessionId: "aaaa-1"), Handoff.slug(repoBase: "x", sessionId: "bbbb-1"))
    }

    func testRCName() {
        XCTAssertEqual(Handoff.rcName(sessionName: "Fix login", repoBase: "app", remoteName: "qpc"), "qpc · Fix login")
        XCTAssertEqual(Handoff.rcName(sessionName: "  ", repoBase: "app", remoteName: "qpc"), "qpc · app")
        XCTAssertEqual(Handoff.rcName(sessionName: "unknown", repoBase: "app", remoteName: "home-server"), "home-server · app")
    }

    func testHostValidation() {
        for ok in ["q@qpc", "q@qpc.ts.example", "a_b-c@10.0.0.1", "root@host-1"] {
            XCTAssertTrue(Handoff.isValidHost(ok), ok)
        }
        for bad in ["", "qpc", "q@", "@qpc", "q@qpc; rm -rf /", "-oProxyCommand=x@y", "q@qpc extra", "q@@qpc",
                    "q@qpc\n", "q@q pc", "$(x)@y", "q@qpc:22"] {
            XCTAssertFalse(Handoff.isValidHost(bad), bad)
        }
        XCTAssertNil(QPCRemote(host: "bad host"))
        XCTAssertNotNil(QPCRemote(host: "q@qpc"))
    }

    func testAttachCommand() {
        XCTAssertEqual(QPCRemote.attachCommand(host: "q@qpc", slug: "app-ab12"), "ssh -t q@qpc tmux attach -t mo-app-ab12")
        XCTAssertNil(QPCRemote.attachCommand(host: "q@qpc", slug: "x; reboot"))
        XCTAssertNil(QPCRemote.attachCommand(host: "-x@y", slug: "ok"))
    }

    // MARK: layout / scope

    func testLayoutWithSubdirAndOutside() {
        let home = T.tempDir("home")
        T.write(home + "/proj/sub/deep/f", "x")
        XCTAssertEqual(Handoff.layout(cwd: home + "/proj", toplevel: home + "/proj", home: home)?.rel, "proj")
        let l = Handoff.layout(cwd: home + "/proj/sub/deep", toplevel: home + "/proj", home: home)
        XCTAssertEqual(l?.rel, "proj")
        XCTAssertEqual(l?.subdir, "sub/deep")
        XCTAssertNil(Handoff.layout(cwd: home, toplevel: home, home: home), "repo root == home is refused")
        XCTAssertNil(Handoff.relativeToHome("/opt/x", home: home))
        XCTAssertNil(Handoff.relativeToHome(home, home: home))
        XCTAssertEqual(Handoff.qpcCwd(moRoot: "/home/q/mo", rel: "a/b", subdir: "s"), "/home/q/mo/a/b/s")
        XCTAssertEqual(Handoff.qpcCwd(moRoot: "/home/q/mo", rel: "a/b", subdir: ""), "/home/q/mo/a/b")
    }

    func testScope() {
        let dir = T.tempDir("scope")
        XCTAssertTrue(HandoffScope.all.includes(cwd: "/anything"))
        XCTAssertTrue(HandoffScope.warmOnly.includes(cwd: "/anything"))
        let s = HandoffScope.cwdPrefix(dir + "/spike")
        XCTAssertTrue(s.includes(cwd: dir + "/spike"))
        XCTAssertTrue(s.includes(cwd: dir + "/spike/app"))
        XCTAssertFalse(s.includes(cwd: dir + "/spike2/app"), "prefix match must respect path boundaries")
        XCTAssertFalse(s.includes(cwd: dir))
    }

    // MARK: grouping + skip rules

    private func session(_ id: String, _ cwd: String, pid: pid_t = 1, name: String = "n") -> ClaudeSession {
        ClaudeSession(pid: pid, sessionId: id, cwd: cwd, name: name, kind: "k", entrypoint: "e")
    }

    func testGroupingByRepo() {
        let home = T.tempDir("grp")
        for d in ["a/sub", "b", "plain"] { T.write(home + "/\(d)/f", "x") }
        let tops = [home + "/a": home + "/a", home + "/a/sub": home + "/a", home + "/b": home + "/b"]
        let sessions = [session("s1", home + "/a"), session("s2", home + "/a/sub"),
                        session("s3", home + "/b"), session("s4", home + "/plain"),
                        session("s5", "/opt/elsewhere"), session("s6", home)]
        let r = Handoff.group(sessions, home: home, toplevelOf: { tops[$0] })
        XCTAssertEqual(r.groups.map(\.rel), ["a", "b"])
        XCTAssertEqual(r.groups[0].sessions.map(\.session.sessionId), ["s1", "s2"])
        XCTAssertEqual(r.groups[0].sessions.map(\.subdir), ["", "sub"])
        let reasons = Dictionary(uniqueKeysWithValues: r.skipped.map { ($0.sessionId, $0.reason) })
        XCTAssertEqual(reasons["s4"], SkipReason.notARepo.text)
        XCTAssertEqual(reasons["s5"], SkipReason.outsideHome.text)
        XCTAssertEqual(reasons["s6"], SkipReason.homeItself.text, "the ~ session is skipped, with its own wording")
        XCTAssertEqual(SkipReason.homeItself.text, "in your home folder itself, not inside a repo")
        XCTAssertEqual(SkipReason.outsideHome.text, "outside your home folder", "kept for genuinely outside paths")
        XCTAssertNotEqual(reasons["s5"], reasons["s6"])
        XCTAssertFalse(r.skipped.contains { $0.failed }, "rule skips are not failures")
    }

    func testPorcelainParsing() {
        let raw = " M a.txt\0?? new file.txt\0R  new.txt\0old.txt\0A  sub\0"
        let e = GitOps.parsePorcelainZ(raw)
        XCTAssertEqual(e.map(\.path), ["a.txt", "new file.txt", "new.txt", "sub"])
        XCTAssertEqual(e[0].xy, " M")
        XCTAssertEqual(GitOps.dirtySubmodules(e, submodulePaths: ["sub", "other"]), ["sub"])
        XCTAssertEqual(GitOps.dirtySubmodules(e, submodulePaths: []), [])
    }

    func testLFSParsing() {
        let out = "big.bin\0filter\0lfs\0plain.txt\0filter\0unspecified\0also.psd\0filter\0lfs\0"
        XCTAssertEqual(GitOps.lfsPaths(checkAttrZ: out), ["big.bin", "also.psd"])
        XCTAssertEqual(GitOps.lfsPaths(checkAttrZ: ""), [])
    }

    func testInProgressMarkers() {
        let g = T.tempDir("gitdir")
        XCTAssertNil(GitOps.inProgressOperation(gitDir: g))
        T.write(g + "/MERGE_HEAD", "x")
        XCTAssertEqual(GitOps.inProgressOperation(gitDir: g), "merge")
        try! FileManager.default.createDirectory(atPath: g + "/rebase-merge", withIntermediateDirectories: true)
        XCTAssertEqual(GitOps.inProgressOperation(gitDir: g), "rebase")
    }

    func testInspectRealRepos() {
        // clean → ok
        let r = T.tempDir("insp") + "/r"
        T.initRepo(r)
        XCTAssertEqual(GitOps.inspect(r), .skip(.noCommits))
        T.write(r + "/a.txt", "1"); T.git(r, "add", "-A"); T.git(r, "commit", "-qm", "i")
        guard case .ok(let b, _) = GitOps.inspect(r) else { return XCTFail("clean repo should be ok") }
        XCTAssertEqual(b, "main")
        // detached
        let head = T.git(r, "rev-parse", "HEAD")
        T.git(r, "checkout", "-q", "--detach", head)
        XCTAssertEqual(GitOps.inspect(r), .skip(.detachedHead))
        T.git(r, "checkout", "-q", "main")
        // merge in progress (marker file is what git itself leaves)
        T.write(r + "/.git/MERGE_HEAD", head + "\n")
        XCTAssertEqual(GitOps.inspect(r), .skip(.operationInProgress("merge")))
        try! FileManager.default.removeItem(atPath: r + "/.git/MERGE_HEAD")
        // changed LFS file
        T.write(r + "/.gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        T.write(r + "/m.bin", "pointer"); T.git(r, "add", "-A"); T.git(r, "commit", "-qm", "lfs")
        XCTAssertNotNil({ if case .ok = GitOps.inspect(r) { return 1 } else { return nil } }(), "clean LFS repo is fine")
        T.write(r + "/m.bin", "changed")
        XCTAssertEqual(GitOps.inspect(r), .skip(.lfsChanges(["m.bin"])))
    }

    func testInspectDirtySubmodule() {
        let base = T.tempDir("sm")
        let sub = base + "/sub", main = base + "/main"
        T.initRepo(sub); T.write(sub + "/s.txt", "s"); T.git(sub, "add", "-A"); T.git(sub, "commit", "-qm", "s")
        T.initRepo(main); T.write(main + "/a", "a"); T.git(main, "add", "-A"); T.git(main, "commit", "-qm", "a")
        T.git(main, "-c", "protocol.file.allow=always", "submodule", "add", "-q", sub, "vendor")
        T.git(main, "commit", "-qm", "add sub")
        guard case .ok = GitOps.inspect(main) else { return XCTFail("clean submodule is movable") }
        T.write(main + "/vendor/untracked.txt", "dirty")
        XCTAssertEqual(GitOps.inspect(main), .skip(.dirtySubmodules(["vendor"])))
    }

    // MARK: session files, transcripts, env

    func testTranscriptLookup() {
        let proj = T.tempDir("proj")
        let cwd = "/Users/x/My Drive/app"
        T.write("\(proj)/\(Handoff.encodePath(cwd))/sid1.jsonl", "{}")
        let t = Handoff.transcript(sessionId: "sid1", cwd: cwd, projectsDir: proj)
        XCTAssertNotNil(t)
        XCTAssertNil(t?.siblingDir, "no sibling dir unless it exists (openrsync errors otherwise)")
        try! FileManager.default.createDirectory(atPath: "\(proj)/\(Handoff.encodePath(cwd))/sid1", withIntermediateDirectories: true)
        XCTAssertNotNil(Handoff.transcript(sessionId: "sid1", cwd: cwd, projectsDir: proj)?.siblingDir)
        XCTAssertNil(Handoff.transcript(sessionId: "missing", cwd: cwd, projectsDir: proj))
    }

    func testUnreadableSessionFilesAndPidMatch() {
        let dir = T.tempDir("sess")
        let me = getpid()
        T.write("\(dir)/\(me).json", "{\"pid\": \(me), \"sessionId\": \"abc\"}trailing junk")
        T.write("\(dir)/99999999.json", "garbage")                           // dead pid: not reported
        T.write("\(dir)/\(getppid()).json", "{\"pid\": \(getppid()), \"sessionId\": \"ok\"}")
        XCTAssertEqual(Handoff.unreadableSessionFiles(dir: dir), ["\(me).json"])
        XCTAssertFalse(Handoff.sessionFileMatches(pid: me, sessionId: "abc", dir: dir), "junk-trailing file doesn't decode")
        XCTAssertTrue(Handoff.sessionFileMatches(pid: getppid(), sessionId: "ok", dir: dir))
        XCTAssertFalse(Handoff.sessionFileMatches(pid: getppid(), sessionId: "other", dir: dir))
    }

    func testChildEnvScrub() {
        let env = ChildEnv.make(["GIT_INDEX_FILE": "/tmp/x"], base: [
            "CLAUDECODE": "1", "CLAUDE_CODE_ENTRYPOINT": "cli", "AI_AGENT": "x", "PATH": "/usr/bin",
            "HOME": "/h", "GIT_DIR": "/nope",
        ])
        XCTAssertNil(env["CLAUDECODE"]); XCTAssertNil(env["CLAUDE_CODE_ENTRYPOINT"])
        XCTAssertNil(env["AI_AGENT"]); XCTAssertNil(env["GIT_DIR"])
        XCTAssertEqual(env["PATH"], "/usr/bin"); XCTAssertEqual(env["GIT_INDEX_FILE"], "/tmp/x")
        XCTAssertEqual(env["GIT_TERMINAL_PROMPT"], "0")
    }

    func testRecordsRoundTrip() {
        let r = QPCSessionRecord(sessionId: "s", toplevel: "/t", rel: "r", subdir: "", cwd: "/t", branch: "main",
                                 base: "a", snap: "b", slug: "x-ab12", rcName: "qpc · x", name: "n",
                                 movedAt: Date(timeIntervalSince1970: 1_700_000_000), forkId: nil)
        let back = Handoff.loadRecords(Handoff.saveRecords(["s": r]))
        XCTAssertEqual(back, ["s": r])
        XCTAssertEqual(Handoff.loadRecords(nil), [:])
        XCTAssertEqual(Handoff.loadRecords(Data("junk".utf8)), [:])
    }

    func testRecordWithoutPendingFieldStillDecodes() throws {
        // Records saved by an earlier build have no `pending` key.
        let r = QPCSessionRecord(sessionId: "s", toplevel: "/t", rel: "r", subdir: "", cwd: "/t", branch: "main",
                                 base: "a", snap: "b", slug: "x-ab12", rcName: "x", name: "n", movedAt: Date(), forkId: nil)
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        XCTAssertNil(obj["pending"])
        obj["pending"] = nil
        let back = try JSONDecoder().decode(QPCSessionRecord.self, from: JSONSerialization.data(withJSONObject: obj))
        XCTAssertNil(back.pending)
        var p = r; p.pending = true
        XCTAssertEqual(try JSONDecoder().decode(QPCSessionRecord.self, from: JSONEncoder().encode(p)).pending, true)
    }

    func testReconcilePureLogic() throws {
        func state(_ id: String, status: String = "running", cwd: String? = "/h/p", top: String? = "/h/p") throws -> QPCRemote.SessionState {
            var d: [String: Any] = ["sessionId": id, "slug": "p-" + id, "status": status, "rel": "p", "subdir": "",
                                    "branch": "main", "base": "a", "snap": "b", "rcName": "x", "startedAt": 1_700_000_000]
            if let cwd { d["macCwd"] = cwd }
            if let top { d["macToplevel"] = top; d["name"] = "nm" }
            return try JSONDecoder().decode(QPCRemote.SessionState.self, from: JSONSerialization.data(withJSONObject: d))
        }
        func rec(_ id: String, pending: Bool?, cwd: String = "/h/p") -> QPCSessionRecord {
            QPCSessionRecord(sessionId: id, toplevel: "/h/p", rel: "p", subdir: "", cwd: cwd, branch: "main", base: "a", snap: "b",
                             slug: "p-" + id, rcName: "x", name: "n", movedAt: Date(timeIntervalSince1970: 5), forkId: nil, pending: pending)
        }
        let known = try state("known"), orphan = try state("orphan"), done = try state("done", status: "retired")
        let outside = try state("outside", cwd: "/elsewhere/x", top: "/elsewhere/x"), noMac = try state("old", cwd: nil, top: nil)
        let r = Handoff.reconcile(records: [rec("known", pending: true), rec("ghost", pending: true), rec("solid", pending: nil)],
                                  qpc: [known, orphan, done, outside, noMac], scope: .all, home: "/h")
        XCTAssertEqual(r.adopted.map(\.sessionId), ["orphan"])
        XCTAssertEqual(r.adopted.first?.name, "nm")
        XCTAssertEqual(r.adopted.first?.movedAt, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(r.confirmed.map(\.sessionId), ["known"])
        XCTAssertEqual(r.dropped.map(\.sessionId), ["ghost"])
        XCTAssertEqual(r.unadoptable, ["p-old"])
        XCTAssertEqual(Set(r.records.map(\.sessionId)), ["known", "orphan", "solid"], "a non-pending record QPC doesn't list stays")
        XCTAssertTrue(r.records.allSatisfy { $0.pending != true })
        // Scope: nothing outside the prefix is adopted, confirmed or dropped.
        let scoped = Handoff.reconcile(records: [rec("ghost", pending: true, cwd: "/h/other")], qpc: [orphan],
                                       scope: .cwdPrefix("/h/zzz"), home: "/h")
        XCTAssertTrue(scoped.adopted.isEmpty && scoped.dropped.isEmpty && scoped.confirmed.isEmpty)
        XCTAssertEqual(scoped.records.map(\.sessionId), ["ghost"])
    }

    // MARK: test-mode guard

    func testHandoffTestModeRefusals() {
        let home = NSHomeDirectory()
        XCTAssertNotNil(HandoffTestMode.refusal(for: nil))
        XCTAssertNotNil(HandoffTestMode.refusal(for: ""))
        XCTAssertNotNil(HandoffTestMode.refusal(for: "relative/path"))
        XCTAssertNotNil(HandoffTestMode.refusal(for: "/"))
        XCTAssertNotNil(HandoffTestMode.refusal(for: home))
        XCTAssertNotNil(HandoffTestMode.refusal(for: home + "/"))
        XCTAssertNotNil(HandoffTestMode.refusal(for: "/Users"), "a prefix containing home reaches everything")
        XCTAssertNotNil(HandoffTestMode.refusal(for: home + "/Code"))
        XCTAssertNotNil(HandoffTestMode.refusal(for: home + "/Code/personal/apps/mac/midnight-oil"))
        XCTAssertNotNil(HandoffTestMode.refusal(for: Handoff.resolved(home + "/Code") + "/x"), "the symlink target is guarded too")
        XCTAssertNil(HandoffTestMode.refusal(for: home + "/mo-spike2"))
        XCTAssertEqual(HandoffTestMode.argument("--cwd-prefix", in: ["a", "--cwd-prefix", "/p"]), "/p")
        XCTAssertNil(HandoffTestMode.argument("--cwd-prefix", in: ["--cwd-prefix"]))
    }

    func testPrefsSuiteFlag() throws {
        let suite = "com.gokulmc.midnightoil.unittest-\(UUID().uuidString.prefix(8))"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let standard = Preferences(defaults: UserDefaults(suiteName: suite + ".std")!)
        defer { UserDefaults().removePersistentDomain(forName: suite + ".std") }

        // No flag: the standard preferences object, untouched.
        XCTAssertTrue(try HandoffTestMode.preferences(args: ["--handoff-test", "to-qpc"], standard: { standard }) === standard)

        // With the flag: a different object backed by the suite; what it writes never reaches `standard`.
        let args = ["--handoff-test", "to-qpc", "--prefs-suite", suite]
        let p = try HandoffTestMode.preferences(args: args, standard: { standard })
        XCTAssertFalse(p === standard)
        p.warmRepos = ["mo-e2e/a"]
        p.qpcHost = "x@y"
        let rec = QPCSessionRecord(sessionId: "s1", toplevel: "/t", rel: "mo-e2e/a", subdir: "", cwd: "/t", branch: "main",
                                   base: "b", snap: "s", slug: "a-s1", rcName: "qpc · a", name: "a", movedAt: Date(), forkId: nil)
        p.qpcSessions = ["s1": rec]
        XCTAssertEqual(standard.warmRepos, [])
        XCTAssertEqual(standard.qpcHost, "")
        XCTAssertTrue(standard.qpcSessions.isEmpty)
        // A second open of the same suite sees the data (it really is persisted there)...
        let again = try HandoffTestMode.preferences(args: args, standard: { standard })
        XCTAssertEqual(again.warmRepos, ["mo-e2e/a"])
        XCTAssertEqual(again.qpcSessions.keys.sorted(), ["s1"])
        // ... and a fresh suite starts empty with the default host.
        let other = try HandoffTestMode.preferences(args: ["--prefs-suite", suite + "-other"], standard: { standard })
        defer { UserDefaults().removePersistentDomain(forName: suite + "-other") }
        XCTAssertEqual(other.warmRepos, [])
        XCTAssertEqual(other.qpcHost, "")

        // Refusals: never a silent fallback to the real domain.
        for bad in [[ "--prefs-suite" ], ["--prefs-suite", ""], ["--prefs-suite", "com.gokulmc.midnightoil"],
                    ["--prefs-suite", "NSGlobalDomain"], ["--prefs-suite", "a b"], ["--prefs-suite", "a/b"]] {
            XCTAssertThrowsError(try HandoffTestMode.preferences(args: bad, standard: { standard }), "\(bad)")
        }
        XCTAssertNil(HandoffTestMode.suiteRefusal("com.gokulmc.midnightoil.e2e"))
    }

    func testHostFlag() throws {
        let d = UserDefaults(suiteName: "com.gokulmc.midnightoil.unittest-host")!
        defer { UserDefaults().removePersistentDomain(forName: "com.gokulmc.midnightoil.unittest-host") }
        let prefs = Preferences(defaults: d)
        XCTAssertThrowsError(try HandoffTestMode.host(args: [], prefs: prefs), "no host stored and no --host: refused")
        prefs.qpcHost = "u@pref-host"
        XCTAssertEqual(try HandoffTestMode.host(args: ["--handoff-test", "to-mac"], prefs: prefs), "u@pref-host")
        XCTAssertEqual(try HandoffTestMode.host(args: ["--host", "q@qpc-nonexistent"], prefs: prefs), "q@qpc-nonexistent", "flag wins")
        XCTAssertEqual(prefs.qpcHost, "u@pref-host", "the override is for this run only; the pref is not rewritten")
        for bad in [["--host"], ["--host", ""], ["--host", "qpc"], ["--host", "-oProxyCommand=x@y"], ["--host", "q@qpc; rm -rf /"]] {
            XCTAssertThrowsError(try HandoffTestMode.host(args: bad, prefs: prefs), "\(bad)")
        }
        // A bad pref with no flag is also refused.
        prefs.qpcHost = "nonsense"
        XCTAssertThrowsError(try HandoffTestMode.host(args: [], prefs: prefs))
        XCTAssertEqual(try HandoffTestMode.host(args: ["--host", "q@qpc"], prefs: prefs), "q@qpc", "flag rescues a bad pref")
    }

    // MARK: summaries

    func testSummaries() {
        RemoteName.current = "qpc"
        var r = MoveResult()
        r.moved = [MovedSession(sessionId: "a", name: "Fix", repo: "/r/app", slug: "app-ab12", forkId: "f", status: "running", error: nil)]
        r.skipped = [SkippedSession(sessionId: "b", name: "", cwd: "/x/y", reason: "not in a git repository", failed: false)]
        r.ignored = [IgnoredStats(repo: "/r/app", files: 2, bytes: 2048, skipped: ["node_modules/ (denylist)"], error: nil)]
        let s = HandoffSummary.move(r)
        XCTAssertEqual(s.title, "Moved 1 session to qpc")
        XCTAssertTrue(s.body.contains("mo-app-ab12"))
        XCTAssertTrue(s.body.contains("y: not in a git repository"))
        XCTAssertTrue(s.body.contains("node_modules/ (denylist)"))
        XCTAssertFalse(r.hadFailure)
        r.skipped[0] = SkippedSession(sessionId: "b", name: "n", cwd: "/x", reason: "boom", failed: true)
        XCTAssertTrue(r.hadFailure)
        XCTAssertNotNil(HandoffSummary.batteryPush(r))
        XCTAssertNil(HandoffSummary.batteryPush(MoveResult()))
    }

    func testNeedsTrustIsDistinctFromFailedAndRunning() {
        RemoteName.current = "qpc"
        var r = MoveResult()
        r.moved = [MovedSession(sessionId: "a", name: "Fix", repo: "/r/app", slug: "app-ab12", forkId: nil,
                                status: "needsTrust", error: "Claude on QPC is asking to trust /home/q/mo/r/app: attach")]
        let s = HandoffSummary.move(r)
        XCTAssertTrue(s.body.contains("folder-trust prompt"))
        XCTAssertFalse(s.body.contains("didn't start"), "needsTrust is not a failed start")
        XCTAssertFalse(s.body.contains("Now on qpc"))
        XCTAssertTrue(r.hadFailure, "needs the user, so the headless run exits non-zero")
        XCTAssertNil(HandoffSummary.batteryPush(r))
    }

    /// The helper must recognise Claude's trust screen (and only it) so adopt can report needsTrust.
    func testHelperDetectsTheTrustPrompt() throws {
        let script = QPCRemote.bundledScript()!.path
        let code = """
        import importlib.machinery, importlib.util, sys
        l = importlib.machinery.SourceFileLoader("mor", sys.argv[1])
        m = importlib.util.module_from_spec(importlib.util.spec_from_loader("mor", l)); l.exec_module(m)
        trust = " Accessing workspace:\\n /h/x\\n Quick safety check: Is this a project you created or one you trust?\\n \\u276f No, exit\\n   Yes, I trust this folder"
        normal = "\\u276f Remember the codeword. Reply OK.\\n\\u23fa OK"
        print(m.looks_like_trust_prompt(trust), m.looks_like_trust_prompt(normal), m.looks_like_trust_prompt(""))
        """
        let r = SleepHold.shell("/usr/bin/env", ["python3", "-c", code, script], timeout: 20)!
        XCTAssertEqual(r.output.trimmingCharacters(in: .whitespacesAndNewlines), "True False False", r.output)
    }

    /// Pre-trust: only a path strictly inside the helper's ~/mo root; one key set; nothing else touched.
    func testPreTrustIsLimitedToTheMoRootAndTouchesOnlyThatEntry() throws {
        let root = T.tempDir("trust")
        try FileManager.default.createDirectory(atPath: root + "/mo/proj/sub", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/outside", withIntermediateDirectories: true)
        T.write(root + "/claude.json", #"{"userID": "u", "oauthAccount": {"a": 1}, "projects": {"/other": {"hasTrustDialogAccepted": false, "keep": 1}}}"#)
        let script = QPCRemote.bundledScript()!.path
        let code = """
        import importlib.machinery, importlib.util, sys, json
        l = importlib.machinery.SourceFileLoader("mor", sys.argv[1])
        m = importlib.util.module_from_spec(importlib.util.spec_from_loader("mor", l)); l.exec_module(m)
        root = sys.argv[2]; cj = root + "/claude.json"
        out = [m.ensure_trusted(root + "/mo/proj/sub", cj), m.ensure_trusted(root + "/mo/proj/sub", cj)]
        for bad in (root + "/outside", root + "/mo", root + "/mo/../outside", "/"):
            try: m.ensure_trusted(bad, cj); out.append("NOT REFUSED " + bad)
            except m.MoError: out.append("refused")
        d = json.load(open(cj))
        print(json.dumps({"out": out, "keys": sorted(d["projects"]), "other": d["projects"]["/other"],
                          "top": [d["userID"], d["oauthAccount"]],
                          "trusted": d["projects"][m.os.path.realpath(root + "/mo/proj/sub")]["hasTrustDialogAccepted"]}))
        """
        var env = ProcessInfo.processInfo.environment
        env["MO_ROOT"] = root + "/mo"
        let r = SleepHold.shell("/usr/bin/env", ["python3", "-c", code, script, root], timeout: 20, environment: env)!
        let j = try JSONSerialization.jsonObject(with: Data(r.output.utf8)) as! [String: Any]
        XCTAssertEqual(j["out"] as? [String], ["trusted", "already trusted", "refused", "refused", "refused", "refused"], r.output)
        XCTAssertEqual((j["keys"] as? [String])?.count, 2, "only /other and the one trusted path: \(r.output)")
        XCTAssertEqual(j["trusted"] as? Bool, true)
        XCTAssertEqual((j["other"] as? [String: Any])?["hasTrustDialogAccepted"] as? Bool, false, "another project's entry is untouched")
        XCTAssertEqual((j["top"] as? [Any])?.first as? String, "u")
    }
}
