import Foundation
import XCTest
@testable import MidnightOil

enum T {
    /// A fresh directory with symlinks resolved (/var → /private/var), so path
    /// comparisons against git's realpath output hold.
    static func tempDir(_ name: String = "t") -> String {
        let u = FileManager.default.temporaryDirectory
            .appendingPathComponent("mo-test-\(name)-\(UUID().uuidString.prefix(8))")
        try! FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u.resolvingSymlinksInPath().path
    }

    static func write(_ path: String, _ text: String) {
        try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        try! text.write(toFile: path, atomically: true, encoding: .utf8)
    }

    static func read(_ path: String) -> String? { try? String(contentsOfFile: path, encoding: .utf8) }

    static func sparse(_ path: String, bytes: Int) {
        try! FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                 withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: path, contents: nil)
        let h = FileHandle(forWritingAtPath: path)!
        try! h.truncate(atOffset: UInt64(bytes))
        try! h.close()
    }

    @discardableResult
    static func git(_ repo: String, _ args: String...) -> String {
        let r = GitOps.run(repo, args, env: ["GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                                             "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"])
        precondition(r.status == 0, "git \(args) failed: \(r.out)")
        return r.out
    }

    static func initRepo(_ path: String) {
        try! FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        git(path, "init", "-q", "-b", "main")
        git(path, "config", "commit.gpgsign", "false")
    }

    /// path → contents for every file outside .git.
    static func files(_ root: String) -> [String: String] {
        var out: [String: String] = [:]
        let en = FileManager.default.enumerator(atPath: root)!
        for case let p as String in en {
            if p == ".git" || p.hasPrefix(".git/") { continue }
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: root + "/" + p, isDirectory: &isDir)
            if !isDir.boolValue { out[p] = read(root + "/" + p) ?? "<binary>" }
        }
        return out
    }

    static func status(_ repo: String) -> [String] {
        GitOps.run(repo, ["status", "--porcelain=v1", "-uall"], trim: false).out
            .split(separator: "\n").map(String.init).sorted()
    }

    /// Runs the real mo-remote script locally, rooted at `moRoot` instead of ~/mo.
    static func moRemote(_ req: [String: Any], moRoot: String, extraEnv: [String: String] = [:]) -> [String: Any] {
        let script = QPCRemote.bundledScript()!.path
        let body = try! JSONSerialization.data(withJSONObject: req)
        var env = ProcessInfo.processInfo.environment
        env["MO_ROOT"] = moRoot
        for (k, v) in extraEnv { env[k] = v }
        let r = SleepHold.shell("/usr/bin/env", ["python3", script], timeout: 60, stdin: body, environment: env)!
        let line = r.output.split(separator: "\n").last.map(String.init) ?? "{}"
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]) ?? ["ok": false, "raw": r.output]
    }
}
