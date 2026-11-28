// Text for the result alerts and notifications. Pure so the wording is testable.

import Foundation

enum HandoffSummary {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    private static func ignoredLines(_ stats: [IgnoredStats]) -> [String] {
        stats.sorted { $0.repo < $1.repo }.flatMap { s -> [String] in
            let name = (s.repo as NSString).lastPathComponent
            var out: [String] = []
            if s.files > 0 { out.append("\(name): copied \(s.files) git-ignored item(s), \(bytes(s.bytes))") }
            if let e = s.error { out.append("\(name): ignored files not copied: \(e)") }
            if !s.skipped.isEmpty {
                out.append("\(name): left out \(s.skipped.count) (\(s.skipped.prefix(4).joined(separator: ", "))\(s.skipped.count > 4 ? ", …" : ""))")
            }
            return out
        }
    }

    private static func label(_ name: String, _ cwd: String) -> String {
        let n = name.isEmpty ? (cwd as NSString).lastPathComponent : name
        return n
    }

    static func move(_ r: MoveResult) -> (title: String, body: String) {
        if let e = r.preflightError {
            return ("Couldn't reach \(RemoteName.current)", "\(e)\n\nNothing was stopped or changed.")
        }
        var lines: [String] = []
        let ok = r.moved.filter { $0.status != "failed" && $0.status != "needsTrust" }
        let trust = r.moved.filter { $0.status == "needsTrust" }
        let bad = r.moved.filter { $0.status == "failed" }
        if !ok.isEmpty {
            lines.append("Now on \(RemoteName.current):")
            for m in ok {
                lines.append("  • \(label(m.name, m.repo))  (mo-\(m.slug)\(m.status == "starting" ? ", still starting" : ""))")
                if let n = m.note { lines.append("    \(n)") }
            }
        }
        if !trust.isEmpty {
            lines.append("")
            lines.append("On \(RemoteName.current), waiting for you to accept Claude's folder-trust prompt (attach once and choose Yes):")
            lines += trust.map { "  • \(label($0.name, $0.repo))  (mo-\($0.slug)): \($0.error ?? "needs trust")" }
        }
        if !bad.isEmpty {
            lines.append("")
            lines.append("Moved but didn't start on \(RemoteName.current):")
            lines += bad.map { "  • \(label($0.name, $0.repo)): \($0.error ?? "unknown error"). Use “Bring Sessions Back to Mac” to recover the code." }
        }
        if !r.skipped.isEmpty {
            lines.append("")
            lines.append("Not moved:")
            lines += r.skipped.map { "  • \(label($0.name, $0.cwd)): \($0.reason)" }
        }
        let ig = ignoredLines(r.ignored)
        if !ig.isEmpty { lines.append(""); lines += ig }
        if !r.unreadable.isEmpty {
            lines.append("")
            lines.append("Couldn't read \(r.unreadable.joined(separator: ", ")) in ~/.claude/sessions; that session wasn't moved.")
        }
        if lines.isEmpty { lines = ["Nothing to move."] }
        let title: String
        if r.hadFailure { title = "Moved to \(RemoteName.current), with problems" }
        else if ok.isEmpty { title = "Nothing moved" }
        else { title = "Moved \(ok.count) session\(ok.count == 1 ? "" : "s") to \(RemoteName.current)" }
        return (title, lines.joined(separator: "\n"))
    }

    static func bringBack(_ r: BringBackResult) -> (title: String, body: String) {
        if let e = r.preflightError {
            return ("Couldn't reach \(RemoteName.current)", "\(e)\n\nNothing was changed.")
        }
        var lines: [String] = []
        if !r.restored.isEmpty {
            lines.append("Back on this Mac (code restored as uncommitted changes):")
            for s in r.restored {
                let resume = s.forkId.map { "  → resume with: claude --resume \($0)" } ?? ""
                lines.append("  • \(label(s.name, s.repo))\(resume)")
                if let n = s.note { lines.append("    \(n)") }
            }
        }
        if !r.skipped.isEmpty {
            lines.append("")
            lines.append("Not brought back:")
            lines += r.skipped.map { "  • \(label($0.name, $0.cwd)): \($0.reason)" }
        }
        let ig = ignoredLines(r.ignored)
        if !ig.isEmpty { lines.append(""); lines += ig }
        if !r.reconciled.isEmpty {
            lines.append("")
            lines.append("Found \(r.reconciled.count) session(s) already running on \(RemoteName.current) that this Mac had lost track of: "
                         + r.reconciled.joined(separator: ", "))
        }
        if r.droppedPending > 0 {
            lines.append("")
            lines.append("Forgot \(r.droppedPending) half-finished move(s) that never reached \(RemoteName.current).")
        }
        if lines.isEmpty { lines = ["Nothing to bring back."] }
        let title = r.hadFailure ? "Brought back, with problems"
            : (r.restored.isEmpty ? "Nothing brought back"
               : "Brought back \(r.restored.count) session\(r.restored.count == 1 ? "" : "s")")
        return (title, lines.joined(separator: "\n"))
    }

    /// One line for the phone push before a battery-floor sleep.
    static func batteryPush(_ r: MoveResult) -> String? {
        let names = r.moved.filter { $0.status != "failed" && $0.status != "needsTrust" }.map { label($0.name, $0.repo) }
        guard !names.isEmpty else { return nil }
        return "Moved \(names.count) session\(names.count == 1 ? "" : "s") to \(RemoteName.current) before sleeping: " + names.joined(separator: ", ")
    }
}
