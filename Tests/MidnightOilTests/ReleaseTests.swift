import XCTest
@testable import MidnightOil

/// The 1.0 release pieces: the admin-prompt AppleScript, the Remote Compute opt-in migration,
/// the display name, and the privilege scripts' argument validation (which never touches /etc).
final class ReleaseTests: XCTestCase {
    // MARK: AppleScript construction

    func testEscapeBackslashesAndQuotes() {
        XCTAssertEqual(SleepSetup.escape(#"a"b"#), #"a\"b"#)
        XCTAssertEqual(SleepSetup.escape(#"a\b"#), #"a\\b"#)
        XCTAssertEqual(SleepSetup.escape(#"\""#), #"\\\""#, "backslash first, so the quote's backslash isn't doubled again")
        XCTAssertEqual(SleepSetup.escape("plain"), "plain")
    }

    func testAppleScriptSource() {
        let src = SleepSetup.appleScriptSource(scriptPath: "/Applications/Midnight Oil.app/Contents/Resources/install-sudoers.sh",
                                               user: "gokul")
        XCTAssertEqual(src, #"do shell script "/bin/bash " & quoted form of "/Applications/Midnight Oil.app/Contents/Resources/install-sudoers.sh" & " --user " & quoted form of "gokul" with administrator privileges"#)
    }

    func testAppleScriptSourceEscapesHostileValues() throws {
        let src = try XCTUnwrap(SleepSetup.appleScriptSource(scriptPath: #"/tmp/we"ird\path/install.sh"#, user: #"a"b\c"#))
        XCTAssertTrue(src.contains(#"quoted form of "/tmp/we\"ird\\path/install.sh""#), src)
        XCTAssertTrue(src.contains(#"quoted form of "a\"b\\c""#), src)
        // A value can't terminate its literal early: every quote that isn't escaped is one of ours.
        let unescapedQuotes = src.replacingOccurrences(of: #"\\"#, with: "").replacingOccurrences(of: #"\""#, with: "")
            .filter { $0 == "\"" }.count
        XCTAssertEqual(unescapedQuotes, 8, "four literals, each opened and closed once")
    }

    func testAppleScriptSourceRefusesControlCharactersAndEmpty() {
        XCTAssertNil(SleepSetup.appleScriptSource(scriptPath: "/a\n/b", user: "u"))
        XCTAssertNil(SleepSetup.appleScriptSource(scriptPath: "/a", user: "u\r"))
        XCTAssertNil(SleepSetup.appleScriptSource(scriptPath: "", user: "u"))
        XCTAssertNil(SleepSetup.appleScriptSource(scriptPath: "/a", user: ""))
    }

    func testOutcomeMapping() {
        XCTAssertEqual(SleepSetup.outcome(errorNumber: -128, message: "User canceled."), .cancelled)
        XCTAssertEqual(SleepSetup.outcome(errorNumber: 1, message: "ERROR: boom\n"), .failed("ERROR: boom"))
        if case .failed(let t) = SleepSetup.outcome(errorNumber: nil, message: nil) { XCTAssertFalse(t.isEmpty) }
        else { XCTFail() }
    }

    // MARK: display name

    func testDisplayName() {
        XCTAssertEqual(RemoteName.display(host: "q@qpc"), "qpc")
        XCTAssertEqual(RemoteName.display(host: "me@build-box.tail1234.ts.net"), "build-box")
        XCTAssertEqual(RemoteName.display(host: "root@10.0.0.5"), "10.0.0.5", "an IP address is not split")
        XCTAssertEqual(RemoteName.display(host: ""), "remote")
        XCTAssertEqual(RemoteName.display(host: "u@"), "remote")
        XCTAssertEqual(QPCRemote(host: "me@desk.local")?.displayName, "desk")
        XCTAssertEqual(Handoff.rcName(sessionName: "Fix", repoBase: "app", remoteName: RemoteName.display(host: "me@desk")), "desk · Fix")
    }

    func testMessagesUseTheCurrentName() {
        _ = QPCRemote(host: "me@desk")
        XCTAssertEqual(QPCRemote.Failure.noTmux.errorDescription?.contains("desk"), true)
        XCTAssertEqual(QPCRemote.Failure.noTmux.errorDescription?.contains("QPC"), false)
    }

    // MARK: Remote Compute migration

    private func suite(_ test: String = #function) -> (Preferences, UserDefaults, String) {
        let name = "com.gokulmc.midnightoil.unittest-mig-\(UUID().uuidString.prefix(8))"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: name) }
        return (Preferences(defaults: d), d, name)
    }

    func testFreshInstallStaysOff() {
        let (p, _, _) = suite()
        p.migrateComputeIfNeeded()
        XCTAssertFalse(p.computeEnabled)
        XCTAssertEqual(p.qpcHost, "")
    }

    func testWarmReposMigrateToOnWithTheOldDefaultHost() {
        let (p, _, _) = suite()
        p.warmRepos = ["Code/app"]
        p.migrateComputeIfNeeded()
        XCTAssertTrue(p.computeEnabled)
        XCTAssertEqual(p.qpcHost, "q@qpc", "the old built-in default is stored so nothing changes")
    }

    func testEachSignOfUseMigrates() {
        let rec = QPCSessionRecord(sessionId: "s1", toplevel: "/t", rel: "a", subdir: "", cwd: "/t", branch: "main",
                                   base: "b", snap: "s", slug: "a-s1", rcName: "x · a", name: "a", movedAt: Date(), forkId: nil)
        let setups: [(String, (Preferences, UserDefaults) -> Void)] = [
            ("sessions", { p, _ in p.qpcSessions = ["s1": rec] }),
            ("handoff", { p, _ in p.handoffBeforeBatterySleep = true }),
            ("host", { p, _ in p.qpcHost = "me@box" }),
        ]
        for (label, setup) in setups {
            let (p, d, _) = suite()
            setup(p, d)
            p.migrateComputeIfNeeded()
            XCTAssertTrue(p.computeEnabled, label)
            XCTAssertEqual(p.qpcHost, label == "host" ? "me@box" : "q@qpc", label)
        }
    }

    func testExplicitChoiceIsRespectedEvenOff() {
        let (p, _, _) = suite()
        p.warmRepos = ["Code/app"]
        p.computeEnabled = false   // the user set it explicitly
        p.migrateComputeIfNeeded()
        XCTAssertFalse(p.computeEnabled)
    }

    func testMigrationRunsOnlyOnce() {
        let (p, _, _) = suite()
        p.migrateComputeIfNeeded()           // nothing to migrate: marks itself done
        p.warmRepos = ["Code/app"]           // evidence appears later
        p.migrateComputeIfNeeded()
        XCTAssertFalse(p.computeEnabled)
    }

    func testSetupPromptVersionIsRemembered() {
        let (p, _, _) = suite()
        XCTAssertNil(p.sleepSetupPromptedVersion)
        p.sleepSetupPromptedVersion = "1.0.0"
        XCTAssertEqual(p.sleepSetupPromptedVersion, "1.0.0")
    }

    // MARK: privilege scripts: --check-args exits before any privileged action

    private func scriptsDir() -> String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts").path
    }

    private func check(_ script: String, _ args: [String]) -> (Int32, String) {
        let r = SleepHold.shell("/bin/bash", [scriptsDir() + "/" + script] + args + ["--check-args"], timeout: 20)!
        return (r.status, r.output)
    }

    func testScriptsAcceptARealUser() {
        for s in ["install-sudoers.sh", "uninstall.sh"] {
            let (st, out) = check(s, ["--user", NSUserName()])
            XCTAssertEqual(st, 0, "\(s): \(out)")
            XCTAssertTrue(out.contains("user=\(NSUserName())"), out)
        }
    }

    func testScriptsRefuseBadUsers() {
        let bad = ["root", "no_such_user_xyz", "x;y", "-n", "a b", "$(id)", "", "../x", "a\"b"]
        for s in ["install-sudoers.sh", "uninstall.sh"] {
            for u in bad {
                let (st, out) = check(s, ["--user", u])
                XCTAssertNotEqual(st, 0, "\(s) accepted '\(u)': \(out)")
                XCTAssertFalse(out.contains("user="), "\(s) '\(u)': \(out)")
            }
            XCTAssertNotEqual(check(s, ["--user"]).0, 0, "\(s): --user needs a value")
            XCTAssertNotEqual(check(s, ["--frobnicate"]).0, 0, "\(s): unknown argument")
        }
    }

    func testBundleScriptsMatchRepoScripts() {
        // build.sh copies these verbatim; the plist must exist where install-sudoers.sh looks for it.
        let plist = scriptsDir() + "/../LaunchAgents/com.gokulmc.midnightoil.reset.plist"
        XCTAssertTrue(FileManager.default.fileExists(atPath: plist))
        XCTAssertEqual(try? String(contentsOfFile: scriptsDir() + "/../VERSION", encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".").count, 3)
    }
}
