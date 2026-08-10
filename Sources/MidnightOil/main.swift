import AppKit

// Top-level code runs on the main thread, but the compiler can't infer that, so
// AppDelegate's @MainActor isolation has to be asserted explicitly.
// The delegate is held in a global because NSApplication.delegate is unowned.
let appDelegate = MainActor.assumeIsolated { AppDelegate() }

MainActor.assumeIsolated {
    let app = NSApplication.shared
    app.delegate = appDelegate
    // Menu bar only — no Dock icon. Info.plist sets LSUIElement too; this covers
    // running the binary directly during development.
    app.setActivationPolicy(.accessory)
    app.run()
}
