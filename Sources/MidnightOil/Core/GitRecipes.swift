// The git half of a handoff, on the Mac. Recipes were pinned by a hand-run spike
// (snap.sh / mac_return.sh); their QPC twins live in scripts/qpc/mo-remote.
//
// Invariants: HEAD, branches and the real index never move while snapshotting
// (a temp index is used), pushes go only to refs/mo/*, and the return trip refuses
// anything but "Mac untouched since the handoff + QPC is a fast-forward".

import Foundation

/// Environment for every child process we spawn: no CLAUDE* / AI_AGENT vars (so a
/// spawned claude or git hook doesn't think it is inside the orchestrating session)
/// and none of git's repo-redirecting variables.
enum ChildEnv {
    static func make(_ extra: [String: String] = [:],
                     base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base.filter { k, _ in
            !k.hasPrefix("CLAUDE") && !k.hasPrefix("AI_AGENT")
                && !["GIT_INDEX_FILE", "GIT_DIR", "GIT_WORK_TREE"].contains(k)
        }
        env["GIT_TERMINAL_PROMPT"] = "0"
        for (k, v) in extra { env[k] = v }
        return env
    }
}

enum GitOps {
    struct Failure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    static let remoteName = "qpc"
    /// git's ssh: the same options (and shared connection) as every other call to QPC.
    static var sshCommand: String { QPCRemote.sshCommand }

    // MARK: - Running git

    @discardableResult
    static func run(_ repo: String, _ args: [String], env: [String: String] = [:],
                    stdin: Data? = nil, timeout: TimeInterval = 60,
                    trim: Bool = true) -> (status: Int32, out: String) {
        guard let r = SleepHold.shell("/usr/bin/git", ["-C", repo] + args, timeout: timeout,
                                      stdin: stdin, environment: ChildEnv.make(env)) else {
            return (-1, "could not launch git")
        }
        // Not trimmed for -z output: porcelain lines start with a meaningful space.
        return (r.status, trim ? r.output.trimmingCharacters(in: .whitespacesAndNewlines) : r.output)
    }

    @discardableResult
    static func must(_ repo: String, _ args: [String], env: [String: String] = [:],
                     stdin: Data? = nil, timeout: TimeInterval = 60) throws -> String {
        let r = run(repo, args, env: env, stdin: stdin, timeout: timeout)
        guard r.status == 0 else { throw Failure(message: "git \(args.first ?? ""): \(r.out.prefix(300))") }
        return r.out
    }

    /// Last line of git's output; stderr is merged into it and warnings come first.
    private static func lastLine(_ s: String) -> String {
        s.split(separator: "\n").last.map(String.init) ?? ""
    }

    private static func isSHA(_ s: String) -> Bool {
        (s.count == 40 || s.count == 64) && s.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    // MARK: - Queries

    static func toplevel(of cwd: String) -> String? {
        let r = run(cwd, ["rev-parse", "--show-toplevel"])
        let l = lastLine(r.out)
        return r.status == 0 && l.hasPrefix("/") ? l : nil
    }

    static func currentBranch(_ repo: String) -> String? {
        let r = run(repo, ["symbolic-ref", "-q", "--short", "HEAD"])
        return r.status == 0 && !r.out.isEmpty ? lastLine(r.out) : nil
    }

    static func headSHA(_ repo: String) -> String? {
        let r = run(repo, ["rev-parse", "-q", "--verify", "HEAD"])
        let l = lastLine(r.out)
        return r.status == 0 && isSHA(l) ? l : nil
    }

    static func originURL(_ repo: String) -> String? {
        let r = run(repo, ["remote", "get-url", "origin"])
        return r.status == 0 && !r.out.isEmpty ? lastLine(r.out) : nil
    }

    static func gitDir(_ repo: String) -> String? {
        let r = run(repo, ["rev-parse", "--absolute-git-dir"])
        return r.status == 0 ? lastLine(r.out) : nil
    }

    // MARK: - Skip rules

    enum Inspection: Equatable {
        case ok(branch: String, head: String)
        case skip(SkipReason)
    }

    /// Can this repo be moved? Checked before anything is stopped.
    static func inspect(_ repo: String) -> Inspection {
        guard let head = headSHA(repo) else { return .skip(.noCommits) }
        guard let branch = currentBranch(repo) else { return .skip(.detachedHead) }
        if let dir = gitDir(repo), let op = inProgressOperation(gitDir: dir) {
            return .skip(.operationInProgress(op))
        }
        let st = run(repo, ["status", "--porcelain=v1", "-z", "-uall"], timeout: 120, trim: false)
        guard st.status == 0 else { return .skip(.inspectFailed(String(st.out.prefix(120)))) }
        let entries = parsePorcelainZ(st.out)

        let subs = submodulePaths(repo)
        let dirty = dirtySubmodules(entries, submodulePaths: subs)
        if !dirty.isEmpty { return .skip(.dirtySubmodules(dirty)) }

        let changed = entries.map(\.path)
        if !changed.isEmpty {
            let attrs = run(repo, ["check-attr", "-z", "--stdin", "filter"],
                            stdin: Data(changed.joined(separator: "\0").utf8), timeout: 60, trim: false)
            if attrs.status != 0 { return .skip(.inspectFailed(String(attrs.out.prefix(120)))) }
            let lfs = lfsPaths(checkAttrZ: attrs.out)
            if !lfs.isEmpty { return .skip(.lfsChanges(lfs)) }
        }
        return .ok(branch: branch, head: head)
    }

    /// A rebase, merge, cherry-pick, revert or bisect leaves a marker in the git dir.
    static func inProgressOperation(gitDir: String) -> String? {
        let markers: [(String, String)] = [
            ("rebase-merge", "rebase"), ("rebase-apply", "rebase"), ("MERGE_HEAD", "merge"),
            ("CHERRY_PICK_HEAD", "cherry-pick"), ("REVERT_HEAD", "revert"), ("BISECT_LOG", "bisect"),
        ]
        return markers.first { FileManager.default.fileExists(atPath: gitDir + "/" + $0.0) }?.1
    }

    struct PorcelainEntry: Equatable { let xy: String; let path: String }

    /// `git status --porcelain=v1 -z`: `XY path\0`, and renames/copies add `orig\0`.
    static func parsePorcelainZ(_ s: String) -> [PorcelainEntry] {
        let parts = s.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)
        var out: [PorcelainEntry] = []
        var i = 0
        while i < parts.count {
            let e = parts[i]
            i += 1
            guard e.count > 3 else { continue }
            let xy = String(e.prefix(2))
            out.append(PorcelainEntry(xy: xy, path: String(e.dropFirst(3))))
            if xy.contains("R") || xy.contains("C") { i += 1 }   // skip the original path
        }
        return out
    }

    static func submodulePaths(_ repo: String) -> [String] {
        guard FileManager.default.fileExists(atPath: repo + "/.gitmodules") else { return [] }
        let r = run(repo, ["config", "-f", ".gitmodules", "--get-regexp", #"^submodule\..*\.path$"#])
        guard r.status == 0 else { return [] }
        return r.out.split(separator: "\n").compactMap { line in
            line.split(separator: " ", maxSplits: 1).last.map(String.init)
        }
    }

    /// Any change to a submodule entry (new commits, modified or untracked content).
    static func dirtySubmodules(_ entries: [PorcelainEntry], submodulePaths: [String]) -> [String] {
        let subs = Set(submodulePaths)
        return entries.map(\.path).filter { subs.contains($0) }
    }

    /// `git check-attr -z --stdin filter` → `path\0filter\0value\0` triples; keep the lfs ones.
    static func lfsPaths(checkAttrZ s: String) -> [String] {
        let f = s.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var out: [String] = []
        var i = 0
        while i + 2 < f.count {
            if f[i + 2] == "lfs" { out.append(f[i]) }
            i += 3
        }
        return out
    }

    // MARK: - Snapshot

    private static func identity(_ email: String) -> [String: String] {
        ["GIT_AUTHOR_NAME": "mo", "GIT_AUTHOR_EMAIL": email,
         "GIT_COMMITTER_NAME": "mo", "GIT_COMMITTER_EMAIL": email]
    }

    private static func withTempIndex<T>(_ body: ([String: String]) throws -> T) rethrows -> T {
        let tmp = NSTemporaryDirectory() + "mo-idx.\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: tmp) }
        return try body(["GIT_INDEX_FILE": tmp])
    }

    /// Tree of the whole worktree (untracked-but-not-ignored files included) built in a
    /// temp index, so HEAD, branches and the real index never move. `budget` bounds the whole
    /// build (each git call gets what is left of it), and every call goes through `SleepHold.shell`
    /// with a timeout, so an unreadable file (an online-only Google Drive file) can't hang it.
    static func worktreeTree(_ repo: String, budget: TimeInterval = 120) throws -> String {
        let t0 = Date()
        func left() -> TimeInterval { max(1, budget - Date().timeIntervalSince(t0)) }
        return try withTempIndex { env in
            try must(repo, ["read-tree", "HEAD"], env: env, timeout: min(60, left()))
            try must(repo, ["add", "-A"], env: env, timeout: left())
            let t = lastLine(try must(repo, ["write-tree"], env: env, timeout: min(60, left())))
            guard isSHA(t) else { throw Failure(message: "write-tree gave \(t)") }
            return t
        }
    }

    /// A worktree snapshot: the tree, and a commit (parent = HEAD) holding it. Not on any branch.
    struct Snapshot: Equatable {
        let tree: String
        let commit: String
    }

    static func snapshotWithTree(_ repo: String, budget: TimeInterval = 60) throws -> Snapshot {
        let t0 = Date()
        let tree = try worktreeTree(repo, budget: budget)
        let c = lastLine(try must(repo, ["commit-tree", tree, "-p", "HEAD", "-m", "mo snapshot"],
                                  env: identity("mo@local"), timeout: max(1, min(30, budget - Date().timeIntervalSince(t0)))))
        guard isSHA(c) else { throw Failure(message: "commit-tree gave \(c)") }
        return Snapshot(tree: tree, commit: c)
    }

    /// A commit (parent = HEAD) holding the whole worktree. Not on any branch.
    static func snapshot(_ repo: String) throws -> String {
        try snapshotWithTree(repo, budget: 120).commit
    }

    static func setRef(_ repo: String, _ ref: String, _ sha: String) throws {
        try must(repo, ["update-ref", ref, sha])
    }

    // MARK: - Remote + push

    /// The `qpc` remote: ssh://user@host/<moRoot>/<rel>, added (or corrected) on use.
    static func ensureRemote(_ repo: String, url: String) throws {
        let cur = run(repo, ["remote", "get-url", remoteName])
        if cur.status != 0 {
            try must(repo, ["remote", "add", remoteName, url])
        } else if lastLine(cur.out) != url {
            try must(repo, ["remote", "set-url", remoteName, url])
        }
    }

    /// Only ever touches refs/mo/*. --no-verify: a pre-push hook has no business here.
    static func push(_ repo: String, head: String, snap: String, sessionIds: [String]) throws {
        var specs: [String] = []
        for sid in sessionIds {
            specs.append("+\(head):refs/mo/base-\(sid)")
            specs.append("+\(snap):refs/mo/\(sid)")
        }
        try must(repo, ["push", "-q", "--no-verify", remoteName] + specs,
                 env: ["GIT_SSH_COMMAND": sshCommand], timeout: 180)
    }

    // MARK: - Return trip

    enum ReturnError: LocalizedError, Equatable {
        case notOnBranch(String)
        case notFastForward(String)
        case macChanged
        case missingSnapshot
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .notOnBranch(let b): return "the Mac isn't on \(b) any more"
            case .notFastForward(let b): return "\(RemoteName.current)'s \(b) isn't a fast-forward of the Mac's"
            case .macChanged: return "Mac changed since handoff"
            case .missingSnapshot: return "the handoff snapshot is missing on this Mac"
            case .failed(let m): return m
            }
        }
    }

    /// Cheap checks that need nothing from QPC; run them before retiring anything there.
    static func macPrecheck(_ repo: String, sid: String, branch: String) throws {
        guard FileManager.default.fileExists(atPath: repo) else { throw ReturnError.failed("repo folder is gone") }
        guard currentBranch(repo) == branch else { throw ReturnError.notOnBranch(branch) }
        let rec = run(repo, ["rev-parse", "--verify", "-q", "refs/mo/\(sid)^{tree}"])
        guard rec.status == 0, isSHA(lastLine(rec.out)) else { throw ReturnError.missingSnapshot }
        let cur = try worktreeTree(repo)
        guard cur == lastLine(rec.out) else { throw ReturnError.macChanged }
    }

    struct ReturnOutcome: Equatable { let head: String; let premac: String }

    /// Fetch QPC's refs into refs/mo-qpc/* (never a local branch), then: the Mac must be
    /// on `branch`, QPC's branch must fast-forward from it, and the Mac worktree must
    /// still equal the snapshot taken at handoff. Then branch + index move to QPC's head
    /// and the worktree takes QPC's uncommitted state, so it shows as ordinary changes.
    /// `refs/mo/<sid>-premac` keeps the pre-return worktree recoverable.
    static func returnToMac(_ repo: String, sid: String, branch: String, backSid: String) throws -> ReturnOutcome {
        try must(repo, ["fetch", "-q", remoteName, "+refs/mo/*:refs/mo-qpc/*"],
                 env: ["GIT_SSH_COMMAND": sshCommand], timeout: 180)
        let back = lastLine(try must(repo, ["rev-parse", "--verify", "refs/mo-qpc/\(backSid)-back^{commit}"]))
        // QPC publishes the commit its worktree sits on as refs/mo/<sid>-head, so this works
        // even when the branch itself was never moved there.
        let qhead = lastLine(try must(repo, ["rev-parse", "--verify", "refs/mo-qpc/\(backSid)-head^{commit}"]))
        guard isSHA(back), isSHA(qhead) else { throw ReturnError.failed("\(RemoteName.current) refs didn't arrive") }

        guard currentBranch(repo) == branch else { throw ReturnError.notOnBranch(branch) }
        guard run(repo, ["merge-base", "--is-ancestor", "HEAD", qhead]).status == 0 else {
            throw ReturnError.notFastForward(branch)
        }
        let recorded = lastLine(try must(repo, ["rev-parse", "refs/mo/\(sid)^{tree}"]))
        let cur = try worktreeTree(repo)
        guard cur == recorded else { throw ReturnError.macChanged }

        let pre = lastLine(try must(repo, ["commit-tree", cur, "-p", "HEAD", "-m", "mo pre-return mac worktree"],
                                    env: identity("mo@local")))
        try setRef(repo, "refs/mo/\(sid)-premac", pre)
        do {
            // index := current worktree (which already matches it), worktree := QPC's snapshot
            try must(repo, ["read-tree", cur])
            try must(repo, ["update-index", "-q", "--refresh"])
            try must(repo, ["read-tree", "-m", "-u", cur, "\(back)^{tree}"])
            // branch + index → QPC head; worktree (the snapshot) is untouched, so it reads as changes
            try must(repo, ["reset", "-q", qhead])
        } catch {
            run(repo, ["reset", "-q"])   // worktree only changes at read-tree -u; put the index back
            throw ReturnError.failed("\(error.localizedDescription) (the pre-return state is saved as refs/mo/\(sid)-premac)")
        }
        let head = headSHA(repo) ?? qhead
        return ReturnOutcome(head: head, premac: pre)
    }

    /// After a successful return: drop the handoff refs (premac stays as the safety net).
    static func cleanupRefs(_ repo: String, sid: String) {
        for ref in ["refs/mo/\(sid)", "refs/mo-qpc/\(sid)", "refs/mo-qpc/base-\(sid)", "refs/mo-qpc/\(sid)-back",
                    "refs/mo-qpc/\(sid)-head"] {
            run(repo, ["update-ref", "-d", ref])
        }
    }
}

// MARK: - Ignored files

/// Which git-ignored files travel to QPC. Twin of filter_ignored in mo-remote.
enum IgnoredFilter {
    struct Entry: Equatable { let path: String; let bytes: Int64 }
    struct Skip: Equatable { let path: String; let reason: String }
    struct Result: Equatable {
        var kept: [Entry] = []
        var skipped: [Skip] = []
        var bytes: Int64 { kept.reduce(0) { $0 + $1.bytes } }
    }

    /// `entries` come from `git ls-files --others --ignored --exclude-standard --directory -z`:
    /// a fully ignored directory is one entry ending in "/".
    static func filter(entries: [String], root: String) -> Result {
        var r = Result()
        let fm = FileManager.default
        for p in entries where !p.isEmpty {
            let parts = p.split(separator: "/").map(String.init)
            if parts.contains(where: { Handoff.denylist.contains($0) }) {
                r.skipped.append(Skip(path: p, reason: "denylist")); continue
            }
            let full = root + "/" + p
            if p.hasSuffix("/") {
                let size = dirSize(full, cap: Handoff.dirCap)
                if size > Handoff.dirCap { r.skipped.append(Skip(path: p, reason: "dir>200MiB")); continue }
                r.kept.append(Entry(path: p, bytes: size))
            } else {
                guard let attrs = try? fm.attributesOfItem(atPath: full),
                      let size = (attrs[.size] as? NSNumber)?.int64Value else { continue }
                if size > Handoff.fileCap { r.skipped.append(Skip(path: p, reason: "file>50MiB")); continue }
                r.kept.append(Entry(path: p, bytes: size))
            }
        }
        return r
    }

    /// Logical bytes under `path` (symlinks not followed); stops early once past `cap`.
    static func dirSize(_ path: String, cap: Int64) -> Int64 {
        guard let en = FileManager.default.enumerator(
            at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey],
            options: [], errorHandler: { _, _ in true }) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in en {
            guard let v = try? url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey, .isSymbolicLinkKey]) else { continue }
            if v.isDirectory == true && v.isSymbolicLink != true { continue }
            total += Int64(v.fileSize ?? 0)
            if total > cap { return total }
        }
        return total
    }

    static func list(repo: String) throws -> Result {
        let r = GitOps.run(repo, ["ls-files", "--others", "--ignored", "--exclude-standard",
                                  "--directory", "-z"], timeout: 120, trim: false)
        guard r.status == 0 else { throw GitOps.Failure(message: "ls-files: \(r.out.prefix(200))") }
        return filter(entries: r.out.split(separator: "\0").map(String.init), root: repo)
    }
}


// MARK: - Online-only (dataless) files

/// Files that exist only in the cloud (Google Drive for desktop under ~/Library/CloudStorage).
/// Reading one blocks until it downloads and can time out, which makes `git add` fail.
/// `lstat` on such a file is instant and does not download it, so the flag is checked that way.
enum Dataless {
    /// `SF_DATALESS` in `st_flags`.
    static let flag: UInt32 = 0x4000_0000

    /// `st_flags` of `path` via lstat, nil when it can't be stat'ed. Injected in tests.
    typealias Flags = (String) -> UInt32?
    static let lstatFlags: Flags = { path in
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_flags : nil
    }

    static func isDataless(_ flags: UInt32?) -> Bool { (flags ?? 0) & flag != 0 }

    /// The entries of `paths` (relative to `root`) whose flags say dataless, in order.
    static func find(paths: [String], root: String, flags: Flags = lstatFlags) -> [String] {
        paths.filter { !$0.isEmpty && isDataless(flags(root + "/" + $0)) }
    }

    enum Scan: Equatable {
        case clean
        case dataless(count: Int, first: String)
        /// The listing failed or timed out; the snapshot guard in the engine still protects.
        case unknown(String)
    }

    /// `git ls-files -z --cached --others --exclude-standard`, then lstat each one.
    static func scan(repo: String, timeout: TimeInterval = 30, flags: Flags = lstatFlags) -> Scan {
        let r = GitOps.run(repo, ["ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                           timeout: timeout, trim: false)
        guard r.status == 0 else { return .unknown(String(r.out.prefix(200))) }
        let hits = find(paths: r.out.split(separator: "\0").map(String.init), root: repo, flags: flags)
        guard let first = hits.first else { return .clean }
        return .dataless(count: hits.count, first: first)
    }

    /// Is the repo inside `root` (default `~/Library/CloudStorage`)? Symlinks resolved on both sides.
    static func isUnderCloudStorage(_ repo: String, root: String) -> Bool {
        Handoff.isInside(Handoff.resolved(repo), prefix: Handoff.resolved(root))
    }
}
