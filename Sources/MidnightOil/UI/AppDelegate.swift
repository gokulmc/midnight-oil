import AppKit
import CoreLocation
import ServiceManagement
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var engine: GuardEngine!
    private var builder: MenuBuilder!
    private let hold = SleepHold()
    /// Held only so the authorization prompt has a live delegate to talk to.
    private let locationManager = CLLocationManager()
    private let notifier = Notifier()
    private var compute: ComputeController!
    private var phoneTimer: Timer?
    private var state = GuardEngine.State()

    func applicationDidFinishLaunching(_ note: Notification) {
        Preferences.shared.migrateComputeIfNeeded()
        if Handoff.isValidHost(Preferences.shared.qpcHost) {
            RemoteName.current = RemoteName.display(host: Preferences.shared.qpcHost)
        }
        engine = GuardEngine(hold: hold,
                             power: PowerMonitor(),
                             thermal: ThermalMonitor(),
                             claude: ClaudeSessionsWatcher(),
                             network: NetworkMonitor())

        builder = MenuBuilder(actions: .init(
            toggleHold: { [weak self] in self?.toggleHold() },
            setAutoOff: { Preferences.shared.autoOffMinutes = $0 },
            openChromeForClaude: { [weak self] in self?.openChromeForClaude() },
            setBatteryFloor: { Preferences.shared.batteryFloor = $0 },
            toggleRequireAdapter: { Preferences.shared.requireAdapter.toggle() },
            toggleReleaseWhenOffline: { Preferences.shared.releaseWhenOffline.toggle() },
            setNetworkSleep: { Preferences.shared.networkSleepMinutes = $0 },
            toggleNudgeRadio: { Preferences.shared.nudgeWiFiRadio.toggle() },
            togglePhoneStatus: {
                let p = Preferences.shared
                p.ntfyEnabled.toggle()
                if p.ntfyEnabled && p.ntfyTopic == nil { p.ntfyTopic = Notifier.generateTopic() }
            },
            configureNtfy: { [weak self] in self?.configureNtfy() },
            setPhoneInterval: { Preferences.shared.ntfyIntervalMinutes = $0 },
            setHotspot: { [weak self] in self?.promptForHotspot() },
            moveToQPC: { [weak self] in self?.compute.moveSessions() },
            bringBackFromQPC: { [weak self] in self?.compute.bringBack() },
            openQPCSession: { [weak self] in self?.compute.open(slug: $0) },
            toggleHandoffBeforeSleep: { Preferences.shared.handoffBeforeBatterySleep.toggle() },
            configureRemoteCompute: { [weak self] in self?.compute.configureRemoteCompute() },
            toggleLaunchAtLogin: { [weak self] in self?.toggleLaunchAtLogin() },
            runSetup: { [weak self] in self?.offerSleepSetup() },
            removeSleepPermission: { [weak self] in self?.removeSleepPermission() },
            quit: { NSApp.terminate(nil) }
        ))

        compute = ComputeController(env: .init(
            notify: { [weak self] in self?.notify($0) },
            present: { [weak self] title, body in
                // Async, not MainActor.run: that never fires while another alert is modal.
                DispatchQueue.main.async { self?.present(title: title, body: body) }
            },
            sessions: { [weak self] in self?.state.sessions ?? [] },
            pushToPhone: { [weak self] event, completion in
                guard let self else { completion(); return }
                self.pushToPhone(priority: .high, event: event, completion: completion)
            }
        ))

        // Settle any half-finished handoff (the Mac died or slept between "adopt" and its reply).
        // Delayed so the network is up; it runs in the background and says nothing unless it finds something.
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) { [weak self] in self?.compute.reconcileInBackground() }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self

        engine.onStateChange = { [weak self] in
            self?.state = $0
            self?.updateIcon($0)
        }
        engine.onGuardRelease = { [weak self] in
            self?.notify($0.userFacingText)
            self?.pushToPhone(priority: .high, event: $0.userFacingText)
        }
        engine.onGuardResume = { [weak self] in
            self?.notify($0.resumeText)
            self?.pushToPhone(priority: .normal, event: $0.resumeText)
        }
        // Delivered on wake, since the Mac is asleep the moment this fires.
        engine.onProlongedOutageSleep = { [weak self] mins in
            self?.notify("Slept — no network for \(mins) minutes, so there was nothing to stay awake for")
        }
        // Battery floor only (GuardEngine enforces that): hand sessions to QPC, then sleep.
        engine.beforeForceSleep = { [weak self] _, deadline, done in
            guard let self else { done(); return }
            self.compute.handoffBeforeSleep(deadline: deadline, done: done)
        }
        engine.start()

        // First launch without the sleep rule: offer it once per app version, a moment after the
        // menu bar icon is up. Switching Keep Awake on without it asks again (toggleHold).
        if Preferences.shared.sleepSetupPromptedVersion != Self.appVersion {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, !SleepHold.isAuthorized() else { return }
                Preferences.shared.sleepSetupPromptedVersion = Self.appVersion
                self.offerSleepSetup()
            }
        }

        requestNotificationPermission()
        updateIcon(state)
        startPhoneHeartbeat()
    }

    // MARK: - Phone status (ntfy)

    /// One-minute tick, but Notifier.shouldPost decides whether anything actually
    /// goes out — heartbeat interval, a 5% battery move, or nothing.
    private func startPhoneHeartbeat() {
        phoneTimer?.invalidate()
        phoneTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            // Timer fires on the main run loop; Swift 6 can't infer that.
            MainActor.assumeIsolated { self?.pushToPhone(priority: .low, event: nil) }
        }
        // Not immediately: NWPathMonitor hasn't reported at launch, so an instant
        // post ships the "…" placeholder as the network name. 10s is plenty.
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.pushToPhone(priority: .low, event: nil)
        }
    }

    private func pushToPhone(priority: Notifier.Priority, event: String?, completion: (() -> Void)? = nil) {
        let prefs = Preferences.shared
        guard prefs.ntfyEnabled, let topic = prefs.ntfyTopic, !topic.isEmpty else { completion?(); return }
        guard notifier.shouldPost(percent: state.power.percent,
                                  intervalMinutes: prefs.ntfyIntervalMinutes,
                                  force: event != nil) else { completion?(); return }

        notifier.post(.init(percent: state.power.percent,
                            onAC: state.power.onAC,
                            isCharging: state.power.isCharging,
                            holding: state.isHolding,
                            parked: state.parked?.waitingText,
                            network: state.network.isOnline ? state.network.interface : "offline",
                            thermal: state.thermal.label,
                            cpuCelsius: state.cpuCelsius,
                            sessions: state.sessions.count),
                      topic: topic, priority: priority, event: event,
                      intervalMinutes: prefs.ntfyIntervalMinutes, completion: completion)
    }

    /// Shows the topic, offers copy, and can roll it if it ever leaks.
    private func configureNtfy() {
        let prefs = Preferences.shared
        if prefs.ntfyTopic == nil { prefs.ntfyTopic = Notifier.generateTopic() }
        let topic = prefs.ntfyTopic ?? ""

        let alert = NSAlert()
        alert.messageText = "Phone status feed"
        alert.informativeText = """
        Subscribe to this topic in the ntfy app on your phone:

        \(topic)

        The topic name is the only thing keeping this private — anyone who knows \
        it can read your Mac's battery and status. Don't paste it anywhere public.

        Heartbeats are sent silently. Only guard events buzz.
        """
        alert.addButton(withTitle: "Copy topic")
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Generate new")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(topic, forType: .string)
        case .alertThirdButtonReturn:
            prefs.ntfyTopic = Notifier.generateTopic()
        default: break
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        phoneTimer?.invalidate()
        // Never leave the flag set behind us — the LaunchAgent is the backstop,
        // but a clean quit should not need it.
        engine.releaseForQuit()
        engine.stop()
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        engine.refreshAuthorization()
        let fresh = builder.build(state, launchAtLogin: isLaunchAtLoginEnabled,
                                 chromeHostRunning: ChromeLauncher.isHostRunning(),
                                 compute: compute.menuState)
        compute.refreshList()   // background; shows up on the next open
        menu.removeAllItems()
        for item in fresh.items {
            fresh.removeItem(item)
            menu.addItem(item)
        }
    }

    private func updateIcon(_ s: GuardEngine.State) {
        guard let button = statusItem.button else { return }
        let name = s.isHolding ? "lamp.desk.fill" : "lamp.desk"
        let description = s.isHolding ? "Midnight Oil: holding awake" : "Midnight Oil: sleep normal"
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)
        image?.isTemplate = true
        button.image = image
        button.appearsDisabled = !s.authorized
    }

    // MARK: - Login item

    private var isLaunchAtLoginEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    private func toggleLaunchAtLogin() {
        do {
            if isLaunchAtLoginEnabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            present(title: "Couldn't change Launch at Login", body: error.localizedDescription)
        }
    }

    // MARK: - Claude in Chrome

    private func openChromeForClaude() {
        guard ChromeLauncher.isInstalled else {
            present(title: "Google Chrome isn't installed",
                    body: "Midnight Oil opens claude.ai in Chrome so the Claude in Chrome extension can attach to Claude Code. Install Chrome and the extension first.")
            return
        }
        // `open` is quick but goes through LaunchServices; never block the main thread on it.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do { try ChromeLauncher.open() }
            catch {
                DispatchQueue.main.async {
                    self?.present(title: "Couldn't open Chrome for Claude", body: error.localizedDescription)
                }
            }
        }
    }

    // MARK: - Notifications

    private var notificationsAvailable: Bool { Bundle.main.bundleIdentifier != nil }

    private func requestNotificationPermission() {
        guard notificationsAvailable else { return }
        UNUserNotificationCenter.current()
            .requestAuthorization(options: [.alert]) { _, _ in }
    }

    /// A guard released the hold while nobody was watching — say so, or the user
    /// discovers it only when their Mac has silently gone to sleep.
    private func notify(_ message: String) {
        guard notificationsAvailable else { return }
        let content = UNMutableNotificationContent()
        content.title = "Midnight Oil"
        content.body = message
        let req = UNNotificationRequest(identifier: UUID().uuidString,
                                        content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    /// SSID + password in one sheet. Uses NSAlert accessory views rather than a
    /// custom window — same reasoning as the stock NSMenu.
    private func promptForHotspot() {
        let alert = NSAlert()
        alert.messageText = "Hotspot to rejoin"
        alert.informativeText = """
        If Wi-Fi drops, Midnight Oil will try to rejoin this network.

        This only works if the hotspot is already broadcasting — it cannot switch \
        your iPhone's hotspot on. For that, turn on Auto-Join Hotspot in \
        System Settings > Wi-Fi.
        """
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if Preferences.shared.hotspotSSID != nil {
            alert.addButton(withTitle: "Forget")
        }

        let ssidField = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        ssidField.placeholderString = "Network name (SSID)"
        ssidField.stringValue = Preferences.shared.hotspotSSID ?? ""
        let passField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        passField.placeholderString = "Password"

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        container.addSubview(ssidField)
        container.addSubview(passField)
        alert.accessoryView = container
        alert.window.initialFirstResponder = ssidField

        let response = alert.runModal()
        let joiner = HotspotJoiner()

        switch response {
        case .alertFirstButtonReturn:
            let ssid = ssidField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ssid.isEmpty else { return }
            Preferences.shared.hotspotSSID = ssid
            // macOS gates Wi-Fi scanning behind Location. Ask now, at the moment
            // the user opts into the feature, rather than at every launch.
            if CLLocationManager().authorizationStatus == .notDetermined {
                locationManager.requestWhenInUseAuthorization()
            }
            if !passField.stringValue.isEmpty,
               !joiner.savePassword(passField.stringValue, ssid: ssid) {
                present(title: "Couldn't save the password",
                        body: "The Keychain rejected the item. The network name was saved, but joining will fail without a password.")
            }
        case .alertThirdButtonReturn:
            if let old = Preferences.shared.hotspotSSID { joiner.deletePassword(ssid: old) }
            Preferences.shared.hotspotSSID = nil
        default:
            break
        }
    }

    // MARK: - Sleep permission (one-click admin setup)

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
    }

    private var setupRunning = false

    private func toggleHold() {
        if !state.isHolding && !SleepHold.isAuthorized() {
            // Turning on without the rule: offer to set it up, then carry on with what was asked.
            offerSleepSetup { [weak self] in self?.engine.setHolding(true) }
            return
        }
        engine.setHolding(!state.isHolding)
    }

    /// Explains the rule, and on "Allow…" installs it behind the standard macOS password prompt.
    /// `afterSuccess` runs once the rule is confirmed working.
    private func offerSleepSetup(afterSuccess: (() -> Void)? = nil) {
        guard !setupRunning else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Allow Midnight Oil to control sleep"
        alert.informativeText = """
        To keep your Mac awake with the lid closed, Midnight Oil needs to run macOS's pmset command as an administrator. macOS will ask for your password once.

        This adds a rule that allows exactly three commands and nothing else:
          pmset -a disablesleep 1
          pmset -a disablesleep 0
          pmset sleepnow

        You can remove it any time from the Midnight Oil menu → Remove Sleep Permission…
        """
        alert.addButton(withTitle: "Allow…")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runPrivileged(.install) { [weak self] outcome in
            guard let self else { return }
            self.engine.refreshAuthorization()
            switch outcome {
            case .cancelled: break
            case .failed(let text):
                self.present(title: "Couldn't set up sleep permission", body: text)
            case .success(let text):
                if SleepHold.isAuthorized() {
                    self.present(title: "Sleep permission is set up",
                                 body: "Midnight Oil can now keep your Mac awake with the lid closed.")
                    afterSuccess?()
                } else {
                    self.present(title: "Couldn't set up sleep permission",
                                 body: text.isEmpty ? "The setup finished, but macOS still doesn't allow the sleep commands." : text)
                }
            }
        }
    }

    private func removeSleepPermission() {
        guard !setupRunning else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Remove sleep permission?"
        alert.informativeText = "This clears the sleep setting, removes the rule and the safety helper. Keep Awake won't work until you set it up again."
        alert.addButton(withTitle: "Remove…")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        runPrivileged(.uninstall) { [weak self] outcome in
            guard let self else { return }
            self.engine.refreshAuthorization()
            switch outcome {
            case .cancelled: break
            case .failed(let text): self.present(title: "Couldn't remove sleep permission", body: text)
            case .success:
                self.present(title: "Sleep permission removed",
                             body: "Midnight Oil can no longer change the sleep setting. You can set it up again from the menu.")
            }
        }
    }

    /// Runs the bundled script behind the admin prompt on a background queue (the prompt blocks
    /// until answered, and must not wedge the menu bar), then hands the outcome back on the main
    /// queue. DispatchQueue.main.async, not MainActor.run: the latter never fires while an alert
    /// is modal.
    private func runPrivileged(_ action: SleepSetup.Action, done: @escaping (SleepSetup.Outcome) -> Void) {
        setupRunning = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let outcome = SleepSetup.run(action)
            DispatchQueue.main.async {
                self?.setupRunning = false
                done(outcome)
            }
        }
    }

    private func present(title: String, body: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = body
        alert.alertStyle = .informational
        alert.runModal()
    }
}
