// Headless handoff runner for safe end-to-end testing:
//   MidnightOil --handoff-test to-qpc|to-mac --cwd-prefix <abs path> [--deadline-seconds N]
//                        [--idle-wait-seconds N]   (default 120; to-qpc only)
//                        [--prefs-suite <name>]    (read/write records, warmRepos and qpcHost in this
//                                                   UserDefaults suite instead of the app's own domain)
//                        [--host <user@host>]      (use this QPC host for the run instead of the pref)
//
// It only ever touches sessions/records whose cwd is inside --cwd-prefix, and the
// prefix is refused if it could reach real work (home, /, anything containing or
// inside ~/Code). Prints the result as JSON; exit 0 = nothing failed, 1 = failures,
// 2 = refused / bad usage.

import Foundation

enum HandoffTestMode {
    /// nil when `prefix` is safe to use, else the reason it was refused.
    static func refusal(for prefix: String?, home: String = NSHomeDirectory()) -> String? {
        guard let prefix, !prefix.isEmpty else { return "--cwd-prefix is required" }
        guard prefix.hasPrefix("/") else { return "--cwd-prefix must be an absolute path" }
        let p = Handoff.resolved(prefix), h = Handoff.resolved(home)
        if p == "/" || p == h { return "refusing --cwd-prefix \(prefix): it is / or your home folder" }
        // A prefix that CONTAINS home (e.g. /Users) would reach every session.
        if Handoff.isInside(h, prefix: p) { return "refusing --cwd-prefix \(prefix): it contains your home folder" }
        // ~/Code is a symlink into Drive; guard both spellings.
        for code in [home + "/Code", h + "/Code", Handoff.resolved(home + "/Code")] {
            if Handoff.isInside(p, prefix: code) || Handoff.isInside(prefix, prefix: code)
                || Handoff.isInside(code, prefix: p) {
                return "refusing --cwd-prefix \(prefix): it touches ~/Code, where real work lives"
            }
        }
        return nil
    }

    static func argument(_ name: String, in args: [String]) -> String? {
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// Why the run can't be set up as asked.
    struct SetupError: Error, Equatable { let message: String }

    /// A suite name is a plain reverse-DNS-ish token, and never the app's own domain (that would be
    /// the standard domain again, defeating the isolation), nor a global one.
    static func suiteRefusal(_ name: String) -> String? {
        let ok = !name.isEmpty && name.count <= 100
            && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-")).contains($0) }
        if !ok { return "invalid --prefs-suite “\(name)” (letters, digits, . _ - only)" }
        let own = Bundle.main.bundleIdentifier ?? "com.gokulmc.midnightoil"
        if name == own || name == "com.gokulmc.midnightoil" || name == "NSGlobalDomain" || name == "Apple Global Domain" {
            return "refusing --prefs-suite \(name): that is the app's own preferences domain"
        }
        return nil
    }

    /// The preferences this run reads and writes: the suite named by `--prefs-suite`, else `standard`
    /// (backward compatible). A `--prefs-suite` with no value is an error, never a silent fallback to
    /// the real domain.
    static func preferences(args: [String], standard: () -> Preferences = { Preferences.shared }) throws -> Preferences {
        guard args.contains("--prefs-suite") else { return standard() }
        guard let name = argument("--prefs-suite", in: args) else { throw SetupError(message: "--prefs-suite needs a name") }
        if let why = suiteRefusal(name) { throw SetupError(message: why) }
        guard let d = UserDefaults(suiteName: name) else { throw SetupError(message: "can't open the prefs suite “\(name)”") }
        return Preferences(defaults: d)
    }

    /// `--host` if given (validated like the pref), else the pref's `qpcHost`.
    static func host(args: [String], prefs: Preferences) throws -> String {
        var h = prefs.qpcHost
        if args.contains("--host") {
            guard let v = argument("--host", in: args) else { throw SetupError(message: "--host needs user@host") }
            h = v
        }
        guard Handoff.isValidHost(h) else { throw SetupError(message: "invalid host: \(h)") }
        return h
    }

    /// Never returns.
    static func run(_ args: [String]) -> Never {
        func die(_ msg: String, _ code: Int32 = 2) -> Never {
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            exit(code)
        }
        guard let mode = argument("--handoff-test", in: args), ["to-qpc", "to-mac"].contains(mode) else {
            die("usage: MidnightOil --handoff-test to-qpc|to-mac --cwd-prefix <abs path> [--deadline-seconds N] [--idle-wait-seconds N] [--prefs-suite <name>] [--host <user@host>]")
        }
        let prefix = argument("--cwd-prefix", in: args)
        if let why = refusal(for: prefix) { die(why) }
        let seconds = argument("--deadline-seconds", in: args).flatMap(Double.init) ?? 300
        let idleWait = argument("--idle-wait-seconds", in: args).flatMap(Double.init) ?? 120
        let prefs: Preferences
        let host: String
        do { prefs = try preferences(args: args); host = try Self.host(args: args, prefs: prefs) }
        catch let e as SetupError { die(e.message) }
        catch { die("\(error)") }
        guard let remote = QPCRemote(host: host) else { die("invalid host: \(host)") }

        let scope = HandoffScope.cwdPrefix(prefix!)
        let engine = HandoffEngine(remote: remote)
        engine.idleWait = idleWait
        engine.hooks.waitingForIdle = { n in
            FileHandle.standardError.write(Data("… Waiting for \(n) busy session(s) to finish their turn (up to \(Int(idleWait)) s)…\n".utf8))
        }
        engine.hooks.progress = { FileHandle.standardError.write(Data(("… " + $0 + "\n").utf8)) }
        engine.hooks.recordAdded = { r in var a = prefs.qpcSessions; a[r.sessionId] = r; prefs.qpcSessions = a }
        engine.hooks.recordRemoved = { sid in var a = prefs.qpcSessions; a[sid] = nil; prefs.qpcSessions = a }
        engine.hooks.warmAdded = { rel in var w = prefs.warmRepos; if !w.contains(rel) { w.append(rel); prefs.warmRepos = w } }

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        DispatchQueue.global().async {
            var failed = false
            var json = Data()
            if mode == "to-qpc" {
                // Live sessions come straight from the same watcher the app uses.
                let watcher = ClaudeSessionsWatcher()
                watcher.refresh()
                let r = engine.moveToQPC(scope: scope, deadline: Date().addingTimeInterval(seconds),
                                         sessions: watcher.sessions, warm: Set(prefs.warmRepos),
                                         existing: Array(prefs.qpcSessions.values))
                failed = r.hadFailure
                json = (try? enc.encode(r)) ?? Data()
            } else {
                let r = engine.bringBack(scope: scope, records: Array(prefs.qpcSessions.values))
                failed = r.hadFailure
                json = (try? enc.encode(r)) ?? Data()
            }
            // Queued after the hooks' main-queue writes, so records are saved before we exit.
            DispatchQueue.main.async {
                FileHandle.standardOutput.write(json + Data("\n".utf8))
                exit(failed ? 1 : 0)
            }
        }
        dispatchMain()
    }
}
