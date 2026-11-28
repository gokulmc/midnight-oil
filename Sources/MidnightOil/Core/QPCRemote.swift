// The Mac's side of talking to QPC: Tailscale preflight, the `mo-remote` helper
// (JSON in, JSON out, over ssh), installing/updating that helper, and rsync.
//
// Every call goes through SleepHold.shell with a timeout and an argv list; nothing
// from a session name, branch or path is ever spliced into a shell string. The
// only remote command strings are the constants below.

import Foundation

struct QPCRemote {
    typealias Runner = (_ path: String, _ args: [String], _ timeout: TimeInterval?,
                        _ stdin: Data?, _ env: [String: String]?) -> (status: Int32, output: String)?

    /// Production runner; tests swap in a fake so no ssh is needed.
    static let defaultRunner: Runner = { path, args, timeout, stdin, env in
        SleepHold.shell(path, args, timeout: timeout, stdin: stdin, environment: env)
    }

    static let tailscalePath = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    /// ssh options for every ssh/git/rsync call. See `SSHOptions`.
    static var sshOptions: [String] { SSHOptions.args }
    static var sshCommand: String { SSHOptions.command }
    /// Fixed remote command strings. The `~` expands on QPC.
    static let helperCommand = "python3 ~/mo/bin/mo-remote"
    static let installCommand = "mkdir -p ~/mo/bin ~/mo/state ~/mo/log && cat > ~/mo/bin/mo-remote.new"
        + " && chmod 755 ~/mo/bin/mo-remote.new && mv ~/mo/bin/mo-remote.new ~/mo/bin/mo-remote"

    // Timeouts (seconds).
    static let sshTimeout: TimeInterval = 30
    static let rsyncTimeout: TimeInterval = 120
    static let preflightTimeout: TimeInterval = 10
    static let pingTimeout: TimeInterval = 40

    let host: String
    /// What the user calls this machine ("qpc" for q@qpc).
    var displayName: String { RemoteName.display(host: host) }
    var run: Runner = QPCRemote.defaultRunner
    var scriptURL: URL? = QPCRemote.bundledScript()

    enum Failure: LocalizedError, Equatable {
        case invalidHost(String)
        case tailscale(String)
        case unreachable(String)
        /// The ssh call hit our own timeout (as opposed to a refusal): worth one more try.
        case timedOut(String)
        case helperMissing
        case notLoggedIn
        case noTmux
        case install(String)
        case remote(String)
        case rsync(String)

        var errorDescription: String? {
            switch self {
            case .invalidHost(let h): return "“\(h)” isn't a valid host (expected user@host)."
            case .tailscale(let m): return m
            case .unreachable(let m): return "Couldn't reach \(RemoteName.current) over ssh: \(m)"
            case .timedOut(let m): return "\(RemoteName.current) didn't answer in time: \(m)"
            case .helperMissing: return "The helper isn't installed on \(RemoteName.current)."
            case .notLoggedIn: return "Claude isn't logged in on \(RemoteName.current). Run `claude` there once and sign in, then try again."
            case .noTmux: return "tmux isn't installed on \(RemoteName.current). Install it there (for example sudo apt install tmux, or brew install tmux)."
            case .install(let m): return "Couldn't install the helper on \(RemoteName.current): \(m)"
            case .remote(let m): return "\(RemoteName.current) said: \(m)"
            case .rsync(let m): return "File copy failed: \(m)"
            }
        }
    }

    init?(host: String, run: @escaping Runner = QPCRemote.defaultRunner, scriptURL: URL? = QPCRemote.bundledScript()) {
        guard Handoff.isValidHost(host) else { return nil }
        self.host = host
        RemoteName.current = RemoteName.display(host: host)
        self.run = run
        self.scriptURL = scriptURL
    }

    // MARK: - Response types

    struct Ping: Decodable, Equatable {
        let version: String
        let claudeLoggedIn: Bool
        let tmux: Bool
        let home: String
        let moRoot: String
        let projects: String
        let staging: String

        // An older helper has no `staging`; derive it so the decode still succeeds and
        // the version check can replace the helper.
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: Keys.self)
            version = try c.decode(String.self, forKey: .version)
            claudeLoggedIn = try c.decode(Bool.self, forKey: .claudeLoggedIn)
            tmux = try c.decode(Bool.self, forKey: .tmux)
            home = try c.decode(String.self, forKey: .home)
            moRoot = try c.decode(String.self, forKey: .moRoot)
            projects = try c.decode(String.self, forKey: .projects)
            staging = try c.decodeIfPresent(String.self, forKey: .staging) ?? moRoot + "/staging"
        }
        private enum Keys: String, CodingKey { case version, claudeLoggedIn, tmux, home, moRoot, projects, staging }
    }
    struct Empty: Decodable {}
    struct PrepareReply: Decodable { let created: Bool; let note: String? }
    struct AdoptReply: Decodable { let alreadyRunning: Bool?; let started: Bool? }
    struct SessionState: Decodable, Equatable {
        let sessionId: String
        let slug: String
        let status: String
        let error: String?
        let forkId: String?
        let alive: Bool?
        // What the Mac needs to rebuild its record if it lost it (helper >= 7; nil from older ones).
        var rel: String? = nil
        var subdir: String? = nil
        var branch: String? = nil
        var base: String? = nil
        var snap: String? = nil
        var rcName: String? = nil
        var macToplevel: String? = nil
        var macCwd: String? = nil
        var name: String? = nil
        var startedAt: Int? = nil
    }
    struct StateReply: Decodable { let state: SessionState }
    struct ListReply: Decodable { let sessions: [SessionState]; let orphans: [String] }
    struct RetireReply: Decodable, Equatable {
        let back: String
        let branch: String
        let head: String
        let forkId: String?
        let encodedDir: String
        let forkHasDir: Bool
    }
    struct IgnoredReply: Decodable { let files: [String]; let bytes: Int64; let skipped: [Skipped]
        struct Skipped: Decodable { let path: String; let reason: String }
    }

    // MARK: - mo-remote calls

    /// One request to the helper. Pure of side effects besides the ssh itself.
    func call<T: Decodable>(_ cmd: String, _ fields: [String: Any] = [:], as type: T.Type,
                            timeout: TimeInterval = QPCRemote.sshTimeout, retryOnTimeout: Bool = false) throws -> T {
        do { return try callOnce(cmd, fields, as: type, timeout: timeout) }
        catch Failure.timedOut where retryOnTimeout {
            // Only for read-only commands: the first ssh after the link has idled can be very slow.
            return try callOnce(cmd, fields, as: type, timeout: timeout)
        }
    }

    private func callOnce<T: Decodable>(_ cmd: String, _ fields: [String: Any], as type: T.Type,
                                        timeout: TimeInterval) throws -> T {
        var req = fields
        req["cmd"] = cmd
        let body = try JSONSerialization.data(withJSONObject: req)
        guard let r = run("/usr/bin/ssh", Self.sshOptions + [host, Self.helperCommand], timeout, body,
                          ChildEnv.make()) else {
            throw Failure.unreachable("couldn't launch ssh")
        }
        return try Self.decode(r.output, status: r.status, as: type)
    }

    /// The helper prints one JSON line; ssh banners and shell noise may surround it.
    static func decode<T: Decodable>(_ output: String, status: Int32, as type: T.Type) throws -> T {
        let line = output.split(separator: "\n").last { $0.hasPrefix("{") && $0.hasSuffix("}") }
        guard let line else {
            // Our own timeout (-2), or ssh giving up on the connect ("Connection timed out",
            // "Operation timed out", "...during banner exchange"): the link may just be waking up.
            // A shared connection that died under us ("mux_client_request_session: read from master
            // failed") is the same story: the next try opens a fresh one.
            if status == -2 || output.contains("timed out") || output.contains("mux_client_request_session") {
                throw Failure.timedOut(String(output.suffix(300)).trimmingCharacters(in: .whitespacesAndNewlines))
            }
            let o = output.trimmingCharacters(in: .whitespacesAndNewlines)
            if o.contains("can't open file") || o.contains("No such file") { throw Failure.helperMissing }
            throw Failure.unreachable(o.isEmpty ? "exit \(status)" : String(o.suffix(300)))
        }
        let data = Data(line.utf8)
        let env = try JSONDecoder().decode(Envelope.self, from: data)
        guard env.ok else { throw Failure.remote(env.error ?? "unknown error") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct Envelope: Decodable { let ok: Bool; let error: String? }

    func ping() throws -> Ping { try call("ping", as: Ping.self, timeout: Self.pingTimeout) }

    func prepare(rel: String, originURL: String?, branch: String) throws -> PrepareReply {
        var f: [String: Any] = ["rel": rel, "branch": branch]
        if let originURL { f["originURL"] = originURL }
        // A first clone can be big; QPC's own connection does the work.
        return try call("prepare", f, as: PrepareReply.self, timeout: 300)
    }

    /// `macToplevel`/`macCwd`/`name` are stored in QPC's state file so a Mac that lost its record
    /// (it died or slept mid-handoff) can rebuild it with `reconcile`.
    func adopt(rel: String, subdir: String, branch: String, base: String, snap: String,
               sessionId: String, slug: String, rcName: String,
               macToplevel: String, macCwd: String, name: String) throws -> AdoptReply {
        try call("adopt", ["rel": rel, "subdir": subdir, "branch": branch, "base": base, "snap": snap,
                           "sessionId": sessionId, "slug": slug, "rcName": rcName,
                           "macToplevel": macToplevel, "macCwd": macCwd, "name": name], as: AdoptReply.self)
    }

    func state(sessionId: String) throws -> SessionState {
        try call("state", ["sessionId": sessionId], as: StateReply.self, timeout: 15, retryOnTimeout: true).state
    }

    func list() throws -> ListReply { try call("list", as: ListReply.self, timeout: 30, retryOnTimeout: true) }

    func retire(sessionId: String) throws -> RetireReply {
        try call("retire", ["sessionId": sessionId], as: RetireReply.self, timeout: 90)
    }

    func ignored(rel: String) throws -> IgnoredReply { try call("ignored", ["rel": rel], as: IgnoredReply.self) }

    func forget(sessionId: String) throws { _ = try call("forget", ["sessionId": sessionId], as: Empty.self) }

    // MARK: - Preflight

    struct TailscaleStatus: Equatable {
        let backendState: String
        /// nil when the peer isn't in the list (e.g. the host isn't a tailnet name).
        let peerOnline: Bool?
    }

    /// `Tailscale status --json` → backend state + whether the QPC peer is online.
    static func parseTailscale(_ data: Data, hostName: String) -> TailscaleStatus? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let backend = root["BackendState"] as? String else { return nil }
        let want = hostName.lowercased().split(separator: ".").first.map(String.init) ?? hostName.lowercased()
        var online: Bool?
        for (_, v) in (root["Peer"] as? [String: Any]) ?? [:] {
            guard let p = v as? [String: Any] else { continue }
            let name = (p["HostName"] as? String)?.lowercased()
            let dns = (p["DNSName"] as? String)?.lowercased().split(separator: ".").first.map(String.init)
            if name == want || dns == want { online = p["Online"] as? Bool; break }
        }
        return TailscaleStatus(backendState: backend, peerOnline: online)
    }

    private func tailscaleStatus() -> TailscaleStatus? {
        let machine = String(host.split(separator: "@").last ?? "")
        guard let r = run(Self.tailscalePath, ["status", "--json"], Self.preflightTimeout, nil, ChildEnv.make()),
              let start = r.output.firstIndex(of: "{") else { return nil }
        return Self.parseTailscale(Data(r.output[start...].utf8), hostName: machine)
    }

    /// Start Tailscale once if it is stopped; refuse if the peer is known to be offline.
    func ensureTailscale() throws {
        guard FileManager.default.isExecutableFile(atPath: Self.tailscalePath) else { return }
        var s = tailscaleStatus()
        if s?.backendState != "Running" {
            _ = run(Self.tailscalePath, ["up"], Self.preflightTimeout, nil, ChildEnv.make())
            s = tailscaleStatus()
        }
        guard let s, s.backendState == "Running" else {
            throw Failure.tailscale("Tailscale isn't running (\(s?.backendState ?? "no status")). Start it and try again.")
        }
        if s.peerOnline == false {
            throw Failure.tailscale("\(RemoteName.current) is offline on the tailnet.")
        }
    }

    /// `VERSION = "x"` from the bundled helper, so the version lives in one place.
    static func bundledVersion(_ scriptURL: URL?) -> String? {
        guard let url = scriptURL, let text = try? String(contentsOf: url, encoding: .utf8),
              let r = text.range(of: #"(?m)^VERSION = "([^"]+)""#, options: .regularExpression) else { return nil }
        return String(text[r]).split(separator: "\"").dropFirst().first.map(String.init)
    }

    static func bundledScript() -> URL? {
        if let u = Bundle.main.url(forResource: "mo-remote", withExtension: nil) { return u }
        // `swift run` / tests: the repo's copy, found relative to this file.
        let dev = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("scripts/qpc/mo-remote")
        return FileManager.default.fileExists(atPath: dev.path) ? dev : nil
    }

    func install() throws {
        guard let url = scriptURL, let data = try? Data(contentsOf: url) else {
            throw Failure.install("the bundled helper script wasn't found")
        }
        guard let r = run("/usr/bin/ssh", Self.sshOptions + [host, Self.installCommand], Self.sshTimeout, data,
                          ChildEnv.make()) else { throw Failure.install("ssh failed") }
        if r.status == -2 { throw Failure.timedOut(r.output.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard r.status == 0 else { throw Failure.install("ssh failed") }
    }

    /// Ping, installing or updating the helper first when it is missing or stale.
    func pingInstalling() throws -> Ping {
        let want = Self.bundledVersion(scriptURL)
        do {
            let p = try ping()
            guard let want, p.version != want else { return p }
        } catch Failure.helperMissing {
            // fall through to install
        }
        try install()
        return try ping()
    }

    /// Everything that must hold before a session is touched. On failure nothing has
    /// been changed anywhere.
    func preflight(requireLogin: Bool = true) throws -> Ping {
        try ensureTailscale()
        let p: Ping
        do { p = try pingInstalling() }
        catch Failure.timedOut {
            // The first ssh after QPC (or the tailnet path) has idled can take 13 s+; one more go.
            p = try pingInstalling()
        }
        guard p.tmux else { throw Failure.noTmux }
        if requireLogin && !p.claudeLoggedIn { throw Failure.notLoggedIn }
        return p
    }

    // MARK: - rsync

    /// openrsync hands a remote path to a remote shell, so spaces and metacharacters
    /// need a backslash. (The paths come from ping/encoding, never from free text.)
    static func remoteSpec(host: String, path: String) -> String {
        let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._/-+,=:@")
        let escaped = path.map { safe.contains($0) ? String($0) : "\\" + String($0) }.joined()
        return "\(host):\(escaped)"
    }

    static func rsyncArgs(sources: [String], dest: String, filesFrom: Bool, update: Bool) -> [String] {
        var a = ["-a", "-e", sshCommand]
        if filesFrom { a += ["--from0", "--files-from=-"] }
        if update { a.append("--update") }
        return a + sources + [dest]
    }

    private func rsync(sources: [String], dest: String, files: [String]?, update: Bool,
                       timeout: TimeInterval) throws {
        let stdin = files.map { Data(($0.joined(separator: "\0") + "\0").utf8) }
        let args = Self.rsyncArgs(sources: sources, dest: dest, filesFrom: files != nil, update: update)
        guard let r = run("/usr/bin/rsync", args, timeout, stdin, ChildEnv.make()) else {
            throw Failure.rsync("couldn't launch rsync")
        }
        guard r.status == 0 else {
            throw Failure.rsync(String(r.output.trimmingCharacters(in: .whitespacesAndNewlines).suffix(300)))
        }
    }

    /// The listed files (paths relative to `localDir`; a trailing "/" means a whole directory).
    func pushFiles(_ files: [String], from localDir: String, toDir remoteDir: String,
                   timeout: TimeInterval = QPCRemote.rsyncTimeout) throws {
        guard !files.isEmpty else { return }
        try rsync(sources: [localDir + "/"], dest: Self.remoteSpec(host: host, path: remoteDir + "/"),
                  files: files, update: true, timeout: timeout)
    }

    func pullFiles(_ files: [String], fromDir remoteDir: String, to localDir: String,
                   timeout: TimeInterval = QPCRemote.rsyncTimeout) throws {
        guard !files.isEmpty else { return }
        try rsync(sources: [Self.remoteSpec(host: host, path: remoteDir + "/")], dest: localDir + "/",
                  files: files, update: true, timeout: timeout)
    }

    /// Whole paths (a transcript file and its sibling dir) into a directory.
    func push(paths: [String], toDir remoteDir: String, timeout: TimeInterval = QPCRemote.rsyncTimeout) throws {
        try rsync(sources: paths, dest: Self.remoteSpec(host: host, path: remoteDir + "/"),
                  files: nil, update: true, timeout: timeout)
    }

    func pull(remotePaths: [String], toDir localDir: String, timeout: TimeInterval = QPCRemote.rsyncTimeout) throws {
        try? FileManager.default.createDirectory(atPath: localDir, withIntermediateDirectories: true)
        try rsync(sources: remotePaths.map { Self.remoteSpec(host: host, path: $0) }, dest: localDir + "/",
                  files: nil, update: true, timeout: timeout)
    }

    // MARK: - Git remote URL

    /// ssh://user@host/<absolute path on QPC>; the path is percent-encoded.
    func gitURL(moRoot: String, rel: String) -> String {
        let path = moRoot + "/" + rel
        let enc = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        return "ssh://\(host)\(enc)"
    }

    // MARK: - Terminal

    /// The command the "Open QPC session" row types into Terminal.
    static func attachCommand(host: String, slug: String) -> String? {
        guard Handoff.isValidHost(host), Handoff.isValidSlug(slug) else { return nil }
        return "ssh -t \(host) tmux attach -t mo-\(slug)"
    }
}

// MARK: - ssh options

/// One set of ssh options for the ssh, git and rsync calls of a handoff. A handoff makes a dozen
/// of them; the first can take 13 s+ after an idle spell, so they share one connection
/// (ControlMaster=auto, kept 60 s after the last use) and fail fast on a dead link
/// (ServerAlive*: a hung connection dies in ~15 s instead of waiting out our timeout).
///
/// The socket lives in a private directory under /tmp: ssh limits the path to ~100 bytes (so
/// not Application Support) and git/rsync split the option string on spaces (so no spaces).
/// `MO_NO_SSH_MUX=1` turns multiplexing off. If the directory can't be made safely it is off too.
enum SSHOptions {
    static let base = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=15",
                       "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=3"]

    static var muxDirectory: String { "/tmp/mo-ssh-\(getuid())" }

    /// Creates the 0700 directory (and refuses one that someone else owns or others can reach).
    static func prepareMuxDirectory(_ dir: String = muxDirectory) -> Bool {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir) {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        var st = stat()
        guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(),
              st.st_mode & 0o077 == 0 else { return false }
        return true
    }

    static let mux: [String] = {
        guard ProcessInfo.processInfo.environment["MO_NO_SSH_MUX"] != "1", prepareMuxDirectory() else { return [] }
        return ["-o", "ControlMaster=auto", "-o", "ControlPath=\(muxDirectory)/%C", "-o", "ControlPersist=60"]
    }()

    static var args: [String] { base + mux }
    static var command: String { "ssh " + args.joined(separator: " ") }
}
