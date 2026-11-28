import XCTest
@testable import MidnightOil

final class QPCRemoteTests: XCTestCase {
    static let pingJSON = #"{"ok": true, "version": "VER", "claudeLoggedIn": LOGGED, "tmux": true, "home": "/home/q", "moRoot": "/home/q/mo", "projects": "/home/q/.claude/projects", "staging": "/home/q/mo/staging"}"#

    /// A scripted runner: records every call, answers tailscale/ssh like QPC would.
    final class Fake {
        var calls: [(path: String, args: [String], stdin: Data?)] = []
        var version: String
        var loggedIn: Bool
        var missingHelper = false
        var tailscaleBackend = "Running"
        var peerOnline = true
        init(version: String, loggedIn: Bool) { self.version = version; self.loggedIn = loggedIn }

        lazy var runner: QPCRemote.Runner = { [self] path, args, _, stdin, _ in
            calls.append((path, args, stdin))
            if path == QPCRemote.tailscalePath {
                if args == ["up"] { tailscaleBackend = "Running"; return (0, "") }
                return (0, #"{"BackendState": "\#(tailscaleBackend)", "Peer": {"x": {"HostName": "qpc", "DNSName": "qpc.ts.net.", "Online": \#(peerOnline)}}}"#)
            }
            guard path == "/usr/bin/ssh" else { return (0, "") }
            if args.last == QPCRemote.installCommand { missingHelper = false; version = QPCRemoteTests.bundled; return (0, "") }
            if missingHelper { return (2, "python3: can't open file '/home/q/mo/bin/mo-remote': [Errno 2] No such file or directory") }
            return (0, "Tailscale SSH banner noise\n" + QPCRemoteTests.pingJSON
                .replacingOccurrences(of: "VER", with: version)
                .replacingOccurrences(of: "LOGGED", with: loggedIn ? "true" : "false"))
        }
        var installs: Int { calls.filter { $0.args.last == QPCRemote.installCommand }.count }
    }

    static var bundled: String { QPCRemote.bundledVersion(QPCRemote.bundledScript())! }

    func testBundledScriptAndVersion() {
        XCTAssertNotNil(QPCRemote.bundledScript())
        XCTAssertFalse(Self.bundled.isEmpty)
    }

    func testDecode() throws {
        let p = try QPCRemote.decode(Self.pingJSON.replacingOccurrences(of: "VER", with: "1").replacingOccurrences(of: "LOGGED", with: "true"),
                                     status: 0, as: QPCRemote.Ping.self)
        XCTAssertEqual(p.moRoot, "/home/q/mo")
        XCTAssertThrowsError(try QPCRemote.decode(#"{"ok": false, "error": "bad slug"}"#, status: 1, as: QPCRemote.Empty.self)) {
            XCTAssertEqual($0 as? QPCRemote.Failure, .remote("bad slug"))
        }
        XCTAssertThrowsError(try QPCRemote.decode("python3: can't open file 'x'", status: 2, as: QPCRemote.Empty.self)) {
            XCTAssertEqual($0 as? QPCRemote.Failure, .helperMissing)
        }
        XCTAssertThrowsError(try QPCRemote.decode("ssh: connect to host qpc port 22: No route to host", status: 255, as: QPCRemote.Empty.self))
        XCTAssertThrowsError(try QPCRemote.decode("[timed out after 30s]", status: -2, as: QPCRemote.Empty.self))
    }

    func testTailscaleParse() {
        let json = #"{"BackendState":"Running","Peer":{"a":{"HostName":"host-a","DNSName":"host-a.ts.x.","Online":true},"b":{"HostName":"qpc","DNSName":"qpc.ts.x.","Online":false}}}"#
        let s = QPCRemote.parseTailscale(Data(json.utf8), hostName: "QPC")
        XCTAssertEqual(s, QPCRemote.TailscaleStatus(backendState: "Running", peerOnline: false))
        XCTAssertEqual(QPCRemote.parseTailscale(Data(json.utf8), hostName: "elsewhere")?.peerOnline, nil)
        XCTAssertNil(QPCRemote.parseTailscale(Data("nope".utf8), hostName: "qpc"))
    }

    func testPreflightRefusesWhenClaudeNotLoggedIn() {
        let fake = Fake(version: Self.bundled, loggedIn: false)
        let remote = QPCRemote(host: "q@qpc", run: fake.runner)!
        XCTAssertThrowsError(try remote.preflight()) { XCTAssertEqual($0 as? QPCRemote.Failure, .notLoggedIn) }
        XCTAssertNoThrow(try remote.preflight(requireLogin: false), "bringing sessions back doesn't need a login")
    }

    func testPreflightInstallsMissingAndStaleHelper() throws {
        let missing = Fake(version: Self.bundled, loggedIn: true); missing.missingHelper = true
        let p = try QPCRemote(host: "q@qpc", run: missing.runner)!.preflight()
        XCTAssertEqual(missing.installs, 1)
        XCTAssertEqual(p.version, Self.bundled)
        XCTAssertEqual(missing.calls.first { $0.args.last == QPCRemote.installCommand }?.stdin,
                       try Data(contentsOf: QPCRemote.bundledScript()!), "the bundled script is what gets installed")

        let stale = Fake(version: "0-old", loggedIn: true)
        _ = try QPCRemote(host: "q@qpc", run: stale.runner)!.preflight()
        XCTAssertEqual(stale.installs, 1)

        let current = Fake(version: Self.bundled, loggedIn: true)
        _ = try QPCRemote(host: "q@qpc", run: current.runner)!.preflight()
        XCTAssertEqual(current.installs, 0)
    }

    func testPreflightTailscale() throws {
        guard FileManager.default.isExecutableFile(atPath: QPCRemote.tailscalePath) else { throw XCTSkip("no Tailscale.app") }
        let stopped = Fake(version: Self.bundled, loggedIn: true); stopped.tailscaleBackend = "Stopped"
        XCTAssertNoThrow(try QPCRemote(host: "q@qpc", run: stopped.runner)!.preflight())
        XCTAssertEqual(stopped.calls.filter { $0.args == ["up"] }.count, 1, "runs `up` once when stopped")

        let offline = Fake(version: Self.bundled, loggedIn: true); offline.peerOnline = false
        XCTAssertThrowsError(try QPCRemote(host: "q@qpc", run: offline.runner)!.preflight())
        XCTAssertTrue(offline.calls.allSatisfy { $0.path != "/usr/bin/ssh" }, "no ssh when the peer is known offline")
    }

    func testSSHOptionsAreSharedByEveryTransport() {
        let o = SSHOptions.args.joined(separator: " ")
        for want in ["BatchMode=yes", "ConnectTimeout=15", "ServerAliveInterval=5", "ServerAliveCountMax=3"] {
            XCTAssertTrue(o.contains(want), want)
        }
        XCTAssertEqual(GitOps.sshCommand, QPCRemote.sshCommand, "git uses the same ssh options")
        XCTAssertTrue(QPCRemote.sshCommand.hasPrefix("ssh "))
        XCTAssertFalse(QPCRemote.sshCommand.contains("  "))
        if SSHOptions.mux.isEmpty { return }   // multiplexing off (MO_NO_SSH_MUX or an unsafe directory)
        XCTAssertTrue(o.contains("ControlMaster=auto") && o.contains("ControlPersist=60"))
        let path = o.components(separatedBy: "ControlPath=")[1].components(separatedBy: " ")[0]
        XCTAssertFalse(path.contains(" "), "git/rsync split the option string on spaces")
        XCTAssertLessThan(path.replacingOccurrences(of: "%C", with: String(repeating: "x", count: 40)).utf8.count + 20, 104,
                          "unix socket paths are limited to ~104 bytes")
    }

    func testMuxDirectoryRefusesUnsafeOwnership() {
        let d = T.tempDir("mux") + "/s"
        XCTAssertTrue(SSHOptions.prepareMuxDirectory(d))
        var st = stat(); lstat(d, &st)
        XCTAssertEqual(st.st_mode & 0o777, 0o700)
        chmod(d, 0o755)
        XCTAssertFalse(SSHOptions.prepareMuxDirectory(d), "a directory others can reach is not used")
    }

    /// ping answers: the first n calls time out the way SleepHold reports it, then QPC answers.
    func testPreflightRetriesPingOnceOnTimeout() throws {
        let fake = Fake(version: Self.bundled, loggedIn: true)
        var timeouts = 1
        let inner = fake.runner
        let remote = QPCRemote(host: "q@qpc", run: { path, args, t, stdin, env in
            if path == "/usr/bin/ssh", timeouts > 0 { timeouts -= 1; return (-2, "[timed out after 40s]") }
            return inner(path, args, t, stdin, env)
        })!
        XCTAssertEqual(try remote.preflight().version, Self.bundled)
        XCTAssertEqual(fake.calls.filter { $0.path == "/usr/bin/ssh" }.count, 1, "one retry, then the real answer")

        // Two timeouts in a row is a real failure, reported as a timeout, not retried forever.
        let fake2 = Fake(version: Self.bundled, loggedIn: true)
        var ssh = 0
        let inner2 = fake2.runner
        let remote2 = QPCRemote(host: "q@qpc", run: { path, args, t, stdin, env in
            if path == "/usr/bin/ssh" { ssh += 1; return (-2, "[timed out after 40s]") }
            return inner2(path, args, t, stdin, env)
        })!
        XCTAssertThrowsError(try remote2.preflight()) {
            guard case QPCRemote.Failure.timedOut = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertEqual(ssh, 2)
    }

    func testSSHConnectTimeoutCountsAsTimeoutAndIsRetried() throws {
        XCTAssertThrowsError(try QPCRemote.decode("ssh: connect to host qpc port 22: Operation timed out", status: 255, as: QPCRemote.Empty.self)) {
            guard case QPCRemote.Failure.timedOut = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try QPCRemote.decode("mux_client_request_session: read from master failed: Broken pipe", status: 255, as: QPCRemote.Empty.self)) {
            guard case QPCRemote.Failure.timedOut = $0 else { return XCTFail("\($0)") }
        }
        let fake = Fake(version: Self.bundled, loggedIn: true)
        var first = true
        let inner = fake.runner
        let remote = QPCRemote(host: "q@qpc", run: { path, args, t, stdin, env in
            if path == "/usr/bin/ssh", first { first = false; return (255, "Connection to 100.64.0.10 port 22 timed out") }
            return inner(path, args, t, stdin, env)
        })!
        XCTAssertNoThrow(try remote.preflight())
    }

    func testRefusalsAreNotRetried() {
        var ssh = 0
        let remote = QPCRemote(host: "q@qpc", run: { path, _, _, _, _ in
            if path == "/usr/bin/ssh" { ssh += 1; return (255, "ssh: connect to host qpc port 22: Connection refused") }
            return (0, #"{"BackendState": "Running", "Peer": {}}"#)
        })!
        XCTAssertThrowsError(try remote.preflight())
        XCTAssertEqual(ssh, 1)
    }

    func testRsyncAndRemotePaths() {
        XCTAssertEqual(QPCRemote.remoteSpec(host: "q@qpc", path: "/home/q/mo/My Drive/a;b/"), #"q@qpc:/home/q/mo/My\ Drive/a\;b/"#)
        let a = QPCRemote.rsyncArgs(sources: ["/src/"], dest: "q@qpc:/d/", filesFrom: true, update: true)
        XCTAssertEqual(a, ["-a", "-e", QPCRemote.sshCommand, "--from0", "--files-from=-", "--update", "/src/", "q@qpc:/d/"])
        XCTAssertFalse(a.contains { $0.hasPrefix("--max-size") })
        let r = QPCRemote(host: "q@qpc")!
        XCTAssertEqual(r.gitURL(moRoot: "/home/q/mo", rel: "Library/My Drive/x"), "ssh://q@qpc/home/q/mo/Library/My%20Drive/x")
    }
}
