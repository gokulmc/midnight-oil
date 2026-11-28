// Stock NSMenu only — no NSPopover, no custom views. Rebuilt on menuWillOpen so
// battery and session counts are always current when you actually look at them.

import AppKit

@MainActor
final class MenuBuilder {
    struct Actions {
        var toggleHold: () -> Void
        var setAutoOff: (Int) -> Void
        var openChromeForClaude: () -> Void
        var setBatteryFloor: (Int) -> Void
        var toggleRequireAdapter: () -> Void
        var toggleReleaseWhenOffline: () -> Void
        var setNetworkSleep: (Int) -> Void
        var toggleNudgeRadio: () -> Void
        var togglePhoneStatus: () -> Void
        var configureNtfy: () -> Void
        var setPhoneInterval: (Int) -> Void
        var setHotspot: () -> Void
        var moveToQPC: () -> Void
        var bringBackFromQPC: () -> Void
        var openQPCSession: (String) -> Void
        var toggleHandoffBeforeSleep: () -> Void
        var configureRemoteCompute: () -> Void
        var toggleLaunchAtLogin: () -> Void
        var runSetup: () -> Void
        var removeSleepPermission: () -> Void
        var quit: () -> Void
    }

    /// What the Compute section needs; built by ComputeController.
    struct ComputeState {
        var records: [QPCSessionRecord] = []
        var alive: [String: Bool] = [:]
        var busy = false
        var canMove = false
        /// Display name of the remote machine ("qpc"), for titles.
        var name = "remote"
    }

    private let actions: Actions
    private let prefs = Preferences.shared

    init(actions: Actions) { self.actions = actions }

    func build(_ state: GuardEngine.State, launchAtLogin: Bool, chromeHostRunning: Bool,
               compute: ComputeState = ComputeState()) -> NSMenu {
        let menu = NSMenu()

        menu.addItem(header(state))

        if !state.authorized {
            menu.addItem(.separator())
            let setup = item("Set Up Sleep Permission…", actions.runSetup)
            setup.image = symbol("lock.shield.fill", .systemRed)
            menu.addItem(setup)
        }

        if let err = state.lastError {
            menu.addItem(.separator())
            let e = disabled(err)
            e.image = symbol("exclamationmark.triangle.fill", .systemOrange)
            menu.addItem(e)
        }

        menu.addItem(.separator())

        let toggle = item("Keep Awake with Lid Closed", actions.toggleHold)
        toggle.state = state.isHolding ? .on : .off
        // Always clickable: without the sleep rule, switching it on offers to set the rule up.
        toggle.image = symbol("lamp.desk")
        menu.addItem(toggle)

        menu.addItem(autoOffMenu())

        menu.addItem(.separator())
        menu.addItem(sessionsMenu(state.sessions))

        // Grey, not orange, for "not running": it's the normal resting state.
        let chrome = disabled(chromeHostRunning ? "Claude in Chrome: host running"
                                                : "Claude in Chrome: host not running")
        chrome.image = symbol("puzzlepiece.extension.fill",
                              chromeHostRunning ? .systemGreen : .secondaryLabelColor)
        menu.addItem(chrome)

        let openChrome = item("Open Chrome for Claude", actions.openChromeForClaude)
        openChrome.image = symbol("globe")
        menu.addItem(openChrome)

        menu.addItem(.separator())
        if prefs.computeEnabled {
            addComputeSection(to: menu, compute)
            menu.addItem(.separator())
        }

        let batt = disabled(batteryLine(state.power))
        batt.image = batteryIcon(state.power)
        menu.addItem(batt)

        let tempSuffix = state.cpuCelsius.map { "  ·  CPU \(Int($0.rounded()))°C" } ?? ""
        let therm = disabled("Thermal: \(state.thermal.label)\(tempSuffix)")
        therm.image = state.thermal >= .serious
            ? symbol("thermometer.high", .systemRed)
            : symbol("thermometer.medium", .secondaryLabelColor)
        menu.addItem(therm)

        let net = disabled(networkLine(state.network))
        net.image = state.network.isOnline
            ? symbol(state.network.isExpensive ? "personalhotspot" : "wifi", .systemGreen)
            : symbol("wifi.slash", .systemRed)
        menu.addItem(net)

        menu.addItem(.separator())

        let adapter = item("Require power adapter", actions.toggleRequireAdapter)
        adapter.state = prefs.requireAdapter ? .on : .off
        adapter.image = symbol("powerplug.fill")
        menu.addItem(adapter)

        menu.addItem(batteryFloorMenu())

        let offline = item("Sleep if network is lost", actions.toggleReleaseWhenOffline)
        offline.state = prefs.releaseWhenOffline ? .on : .off
        offline.image = symbol("wifi.slash")
        menu.addItem(offline)
        menu.addItem(networkSleepMenu())

        let hotspotTitle = prefs.hotspotSSID.map { "Hotspot: \($0)…" } ?? "Hotspot…"
        let hotspotItem = item(hotspotTitle, actions.setHotspot)
        hotspotItem.image = symbol("personalhotspot")
        menu.addItem(hotspotItem)

        let nudge = item("Cycle Wi-Fi to find hotspot", actions.toggleNudgeRadio)
        nudge.state = prefs.nudgeWiFiRadio ? .on : .off
        nudge.image = symbol("antenna.radiowaves.left.and.right")
        menu.addItem(nudge)

        let phone = item("Send status to phone", actions.togglePhoneStatus)
        phone.state = prefs.ntfyEnabled ? .on : .off
        phone.image = symbol("iphone")
        menu.addItem(phone)

        if prefs.ntfyEnabled {
            let feed = item("Phone feed topic…", actions.configureNtfy)
            feed.image = symbol("dot.radiowaves.left.and.right")
            menu.addItem(feed)

            let every = NSMenuItem(title: "Send every", action: nil, keyEquivalent: "")
            every.image = symbol("clock")
            let sub = NSMenu()
            for (label, mins) in [("30 min", 30), ("1 hour", 60), ("2 hours", 120), ("4 hours", 240)] {
                let i = item(label, { [actions] in actions.setPhoneInterval(mins) })
                i.state = prefs.ntfyIntervalMinutes == mins ? .on : .off
                sub.addItem(i)
            }
            every.submenu = sub
            menu.addItem(every)
        }

        if prefs.computeEnabled {
            let handoff = item("Hand Off to \(compute.name) Before Battery Sleep", actions.toggleHandoffBeforeSleep)
            handoff.state = prefs.handoffBeforeBatterySleep ? .on : .off
            handoff.image = symbol("server.rack")
            menu.addItem(handoff)
        }

        let remote = item("Remote Compute…", actions.configureRemoteCompute)
        remote.image = symbol("network")
        menu.addItem(remote)

        if state.authorized {
            let remove = item("Remove Sleep Permission…", actions.removeSleepPermission)
            remove.image = symbol("lock.open")
            menu.addItem(remove)
        }

        let login = item("Launch at Login", actions.toggleLaunchAtLogin)
        login.state = launchAtLogin ? .on : .off
        login.image = symbol("power.circle.fill")
        menu.addItem(login)

        menu.addItem(.separator())
        let quit = item("Quit Midnight Oil", actions.quit, key: "q")
        quit.image = symbol("xmark.circle.fill")
        menu.addItem(quit)

        return menu
    }

    // MARK: - Sections

    private func header(_ s: GuardEngine.State) -> NSMenuItem {
        let text: String
        let icon: NSImage?
        if s.isHolding {
            let held = s.heldDuration.map { " · \(Self.duration($0)) held" } ?? ""
            text = "Lid-close: Awake\(held)"
            icon = symbol("lamp.desk.fill", .systemGreen)
        } else if let parked = s.parked {
            // Parked, not off — it will re-arm itself, and saying so is the whole
            // difference between "waiting" and "you need to do something".
            text = parked.waitingText
            icon = symbol("pause.circle.fill", .systemOrange)
        } else if let r = s.lastRelease, r != .userToggle {
            text = r.userFacingText
            icon = symbol("moon.zzz.fill", .secondaryLabelColor)
        } else {
            text = "Lid-close: Sleeps"
            icon = symbol("moon.zzz.fill", .secondaryLabelColor)
        }
        let i = disabled(text)
        i.image = icon
        return i
    }

    /// Where the sessions are running, and the moves between the two places.
    private func addComputeSection(to menu: NSMenu, _ c: ComputeState) {
        let n = c.records.count
        let header = disabled(n == 0 ? "Compute: This Mac" : "Compute: \(c.name) · \(n) session\(n == 1 ? "" : "s")")
        header.image = n == 0 ? symbol("laptopcomputer", .secondaryLabelColor) : symbol("server.rack", .systemGreen)
        menu.addItem(header)

        let move = item(c.busy ? "Working on \(c.name)…" : "Move Sessions to \(c.name)", actions.moveToQPC)
        move.isEnabled = c.canMove && !c.busy
        move.image = symbol("arrow.up.right.circle")
        menu.addItem(move)

        let back = item("Bring Sessions Back to Mac", actions.bringBackFromQPC)
        back.isEnabled = n > 0 && !c.busy
        back.image = symbol("arrow.down.left.circle")
        menu.addItem(back)

        let open = NSMenuItem(title: "Open \(c.name) Session", action: nil, keyEquivalent: "")
        open.image = symbol("terminal")
        open.isEnabled = n > 0
        if n > 0 {
            let sub = NSMenu()
            for r in c.records {
                let state = c.alive[r.slug].map { $0 ? "running" : "not running" } ?? "…"
                let i = item("mo-\(r.slug)  ·  \(state)", { [actions] in actions.openQPCSession(r.slug) })
                i.image = symbol("circle.fill", c.alive[r.slug] == true ? .systemGreen : .secondaryLabelColor)
                sub.addItem(i)
            }
            open.submenu = sub
        }
        menu.addItem(open)
    }

    private func autoOffMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Auto-off after", action: nil, keyEquivalent: "")
        parent.image = symbol("timer")
        let sub = NSMenu()
        for (label, minutes) in [("Never", 0), ("1 hour", 60), ("4 hours", 240)] {
            let i = item(label, { [actions] in actions.setAutoOff(minutes) })
            i.state = prefs.autoOffMinutes == minutes ? .on : .off
            sub.addItem(i)
        }
        parent.submenu = sub
        return parent
    }

    /// Stage two: how long an outage must last before the Mac is actually slept.
    private func networkSleepMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "…then sleep after", action: nil, keyEquivalent: "")
        parent.image = symbol("moon.zzz.fill")
        let sub = NSMenu()
        for (label, minutes) in [("Never", 0), ("15 min", 15), ("30 min", 30), ("1 hour", 60)] {
            let i = item(label, { [actions] in actions.setNetworkSleep(minutes) })
            i.state = prefs.networkSleepMinutes == minutes ? .on : .off
            sub.addItem(i)
        }
        parent.submenu = sub
        parent.isEnabled = prefs.releaseWhenOffline
        return parent
    }

    private func batteryFloorMenu() -> NSMenuItem {
        let parent = NSMenuItem(title: "Battery floor", action: nil, keyEquivalent: "")
        parent.image = symbol("battery.25")
        let sub = NSMenu()
        for pct in [5, 10, 20, 25, 30, 40] {
            let i = item("\(pct)%", { [actions] in actions.setBatteryFloor(pct) })
            i.state = prefs.batteryFloor == pct ? .on : .off
            sub.addItem(i)
        }
        parent.submenu = sub
        return parent
    }

    private func sessionsMenu(_ sessions: [ClaudeSession]) -> NSMenuItem {
        let parent = NSMenuItem(title: "Claude sessions (\(sessions.count))",
                                action: nil, keyEquivalent: "")
        parent.image = symbol("terminal.fill",
                              sessions.isEmpty ? .systemOrange : .secondaryLabelColor)
        guard !sessions.isEmpty else { return parent }
        let sub = NSMenu()
        for s in sessions {
            sub.addItem(disabled("\(s.name)  ·  \(s.displayPath)"))
        }
        parent.submenu = sub
        return parent
    }

    /// Mirrors the actual charge so the row is scannable without reading it.
    private func batteryIcon(_ p: PowerState) -> NSImage? {
        if p.onAC { return symbol("battery.100.bolt", .systemGreen) }
        if p.percent >= 0 && p.percent <= prefs.batteryFloor {
            return symbol("battery.25", .systemRed)
        }
        return symbol(p.percent >= 50 ? "battery.75" : "battery.25", .secondaryLabelColor)
    }

    private func networkLine(_ n: NetworkState) -> String {
        n.isOnline ? "Network: \(n.interface)" : "Network: offline"
    }

    private func batteryLine(_ p: PowerState) -> String {
        guard p.percent >= 0 else { return "Battery: unknown" }
        let suffix = p.onAC ? (p.isCharging ? "charging" : "on adapter") : "on battery"
        return "Battery \(p.percent)% · \(suffix)"
    }

    // MARK: - Item helpers

    /// Template images track dark mode and the blue highlight automatically.
    /// Status rows pass an explicit colour instead, because "is this good or bad"
    /// should be readable without parsing the words.
    private func symbol(_ name: String, _ color: NSColor? = nil) -> NSImage? {
        let base = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        if let color {
            return img.withSymbolConfiguration(base.applying(.init(paletteColors: [color])))
        }
        let templated = img.withSymbolConfiguration(base)
        templated?.isTemplate = true
        return templated
    }

    private func item(_ title: String, _ handler: @escaping () -> Void, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(Target.run), keyEquivalent: key)
        i.target = Target.shared
        i.representedObject = handler
        return i
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    static func duration(_ t: TimeInterval) -> String {
        let total = Int(t)
        let h = total / 3600, m = (total % 3600) / 60
        return h > 0 ? "\(h)h \(m)m" : "\(m)m"
    }

    /// NSMenuItem needs an ObjC target; this trampolines to the stored closure so
    /// the builder can stay a plain value-shuffling type.
    @objc final class Target: NSObject {
        static let shared = Target()
        @objc func run(_ sender: NSMenuItem) {
            (sender.representedObject as? () -> Void)?()
        }
    }
}
