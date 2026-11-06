// Headless handoff runner for safe end-to-end testing:
//   MidnightOil --handoff-test to-qpc|to-mac --cwd-prefix <abs path> [--deadline-seconds N]
//                        [--idle-wait-seconds N]   (default 120; to-qpc only)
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

    /// Never returns.
    static func run(_ args: [String]) -> Never {
        func die(_ msg: String, _ code: Int32 = 2) -> Never {
            FileHandle.standardError.write(Data((msg + "\n").utf8))
            exit(code)
        }
        guard let mode = argument("--handoff-test", in: args), ["to-qpc", "to-mac"].contains(mode) else {
            die("usage: MidnightOil --handoff-test to-qpc|to-mac --cwd-prefix <abs path> [--deadline-seconds N] [--idle-wait-seconds N]")
        }
        let prefix = argument("--cwd-prefix", in: args)
        if let why = refusal(for: prefix) { die(why) }
        let seconds = argument("--deadline-seconds", in: args).flatMap(Double.init) ?? 300
        let idleWait = argument("--idle-wait-seconds", in: args).flatMap(Double.init) ?? 120
        let prefs = Preferences.shared
        guard let remote = QPCRemote(host: prefs.qpcHost) else { die("invalid qpcHost pref: \(prefs.qpcHost)") }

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
