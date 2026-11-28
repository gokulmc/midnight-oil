// One-click privilege setup: runs the bundled install-sudoers.sh / uninstall.sh as root through
// AppleScript's "do shell script … with administrator privileges" (the standard macOS password
// prompt, branded with this app's name because it runs in-process via NSAppleScript).
//
// The scripts take `--user <name>` because that prompt runs them as root with no SUDO_USER.
// Everything here that can be pure is pure so it can be unit-tested; the NSAppleScript call is
// the only part that needs a real admin prompt.

import Foundation

enum SleepSetup {
    enum Action: String {
        case install = "install-sudoers.sh"
        case uninstall = "uninstall.sh"
    }

    enum Outcome: Equatable {
        case success(String)
        /// The user dismissed the password dialog (AppleScript error -128). Not worth a word.
        case cancelled
        /// The script's own error text (or AppleScript's), verbatim.
        case failed(String)
    }

    /// Escapes a string for use inside an AppleScript double-quoted literal.
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// The AppleScript that runs `scriptPath --user <user>` as an administrator. Both values are
    /// embedded as string literals (escaped) and then shell-quoted by AppleScript's own
    /// `quoted form of`, so neither can break out into the script or the shell. Returns nil for
    /// anything containing control characters, which no real path or user name does.
    static func appleScriptSource(scriptPath: String, user: String) -> String? {
        for s in [scriptPath, user] where s.isEmpty || s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return nil
        }
        return "do shell script \"/bin/bash \" & quoted form of \"\(escape(scriptPath))\""
            + " & \" --user \" & quoted form of \"\(escape(user))\" with administrator privileges"
    }

    /// Maps an NSAppleScript error dictionary's number and message to an outcome.
    static func outcome(errorNumber: Int?, message: String?) -> Outcome {
        if errorNumber == -128 { return .cancelled }
        let text = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(text.isEmpty ? "The setup script failed (error \(errorNumber.map(String.init) ?? "unknown"))." : text)
    }

    static func bundledScript(_ action: Action) -> URL? {
        Bundle.main.url(forResource: action.rawValue, withExtension: nil)
    }

    /// `codesign --verify` of the running app's bundle: the script is about to run as root, so
    /// refuse if anything in Contents/Resources was swapped after signing. (A local build is
    /// signed too, so this holds for it as well; a bare `swift run` has no bundle and is refused.)
    static func bundleIntact(_ bundle: Bundle = .main) -> Bool {
        guard bundle.bundleURL.pathExtension == "app" else { return false }
        return SleepHold.shell("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.bundlePath], timeout: 30)?.status == 0
    }

    /// Blocks until the user has answered the password prompt and the script has finished: call
    /// from a background queue, never the main thread.
    static func run(_ action: Action, user: String = NSUserName()) -> Outcome {
        guard let script = bundledScript(action) else {
            return .failed("The setup script isn't part of this copy of Midnight Oil. Use the app from the downloaded .dmg.")
        }
        guard bundleIntact() else {
            return .failed("Midnight Oil's code signature didn't verify, so it won't run its setup script as an administrator. Re-download the app.")
        }
        guard let source = appleScriptSource(scriptPath: script.path, user: user) else {
            return .failed("Couldn't build the setup command for user “\(user)”.")
        }
        var info: NSDictionary?
        guard let apple = NSAppleScript(source: source) else { return .failed("Couldn't prepare the administrator request.") }
        let result = apple.executeAndReturnError(&info)
        if let info {
            return outcome(errorNumber: info[NSAppleScript.errorNumber] as? Int,
                           message: info[NSAppleScript.errorMessage] as? String)
        }
        return .success(result.stringValue ?? "")
    }
}
