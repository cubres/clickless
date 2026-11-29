import ApplicationServices
import Cocoa

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var permissionTimer: Timer?
    private var extrasTimer: Timer?
    private var tapTimer: Timer?
    private var lastFrontApp: NSRunningApplication?
    private let launchAgentLabel = "io.github.cubres.clickless"

    func applicationDidFinishLaunching(_ note: Notification) {
        FnKeyMode.recoverAfterCrash()
        installSignalHandlers()
        if let id = Bundle.main.bundleIdentifier,
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
            NSApp.terminate(nil)   // already running
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        updateIcon()
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.processIdentifier != getpid() { self?.lastFrontApp = app }
        }
        lastFrontApp = NSWorkspace.shared.frontmostApplication
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        print("\(Date()) Clickless \(version) started, accessibility trusted: \(AXIsProcessTrusted())")
        fflush(stdout)
        startWhenTrusted()
        if CommandLine.arguments.contains("--show") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { ClickMode.shared.enter() }
        }
    }

    func applicationWillTerminate(_ note: Notification) {
        ClickMode.shared.exit(animated: false)
        FnKeyMode.restore()
    }

    private var signalSources: [DispatchSourceSignal] = []

    /// Put the media keys back even when killed during click mode.
    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler {
                FnKeyMode.restore()
                exit(0)
            }
            src.resume()
            signalSources.append(src)
        }
        // Crashes: put the media keys back, then let the default handler run.
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig) { s in
                FnKeyMode.emergencyRestore()
                signal(s, SIG_DFL)
                raise(s)
            }
        }
    }

    // MARK: permission

    private func startWhenTrusted() {
        if AXIsProcessTrusted() && KeyTap.shared.start() {
            permissionTimer?.invalidate()
            permissionTimer = nil
            updateIcon()
            warmUp()
            return
        }
        updateIcon()
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        permissionTimer?.invalidate()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            if AXIsProcessTrusted() && KeyTap.shared.start() {
                self?.permissionTimer?.invalidate()
                self?.permissionTimer = nil
                self?.updateIcon()
                self?.warmUp()
            }
        }
    }

    /// Build the heatmap, find status-item owners, and switch on Chromium/Electron accessibility early.
    private func warmUp() {
        let mode = ClickMode.shared
        // Re-arm the key tap if macOS ever turns it off and does not let us turn it back on.
        tapTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in KeyTap.shared.ensureRunning() }
        DispatchQueue.global(qos: .utility).async {
            mode.scanner.refreshExtrasOwners()
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
                mode.scanner.prepare(app)
            }
        }
        extrasTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async { mode.scanner.refreshExtrasOwners() }
        }
    }

    private func updateIcon() {
        guard let button = statusItem?.button else { return }
        let trusted = AXIsProcessTrusted()
        let name = !trusted ? "exclamationmark.triangle" : (Settings.shared.enabled ? "cursorarrow.click.2" : "cursorarrow.slash")
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Clickless")
        img?.isTemplate = true
        button.image = img
        button.toolTip = trusted ? "Clickless: press Esc twice to click with the keyboard" : "Clickless needs Accessibility access"
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let s = Settings.shared
        let header = NSMenuItem(title: AXIsProcessTrusted() ? "Press Esc twice to click with the keyboard" : "Needs Accessibility access", action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        if !AXIsProcessTrusted() {
            menu.addItem(item("Open Accessibility Settings…", #selector(openAccessibility)))
        }
        menu.addItem(.separator())
        menu.addItem(item("Enabled", #selector(toggleEnabled), on: s.enabled))
        if let app = lastFrontApp, let id = app.bundleIdentifier {
            let i = item("Off in \(app.localizedName ?? id)", #selector(toggleExcluded(_:)), on: s.excluded.contains(id))
            i.representedObject = id
            menu.addItem(i)
        }
        menu.addItem(item("Hints in other visible windows", #selector(toggleOtherWindows), on: s.includeOtherWindows))

        let speed = NSMenu()
        for (title, v) in [("Fast (0.25 s)", 0.25), ("Normal (0.35 s)", 0.35), ("Relaxed (0.5 s)", 0.5)] {
            let i = item(title, #selector(setEscSpeed(_:)), on: abs(s.doubleEscInterval - v) < 0.001)
            i.representedObject = v
            speed.addItem(i)
        }
        let speedItem = NSMenuItem(title: "Esc Esc speed", action: nil, keyEquivalent: "")
        speedItem.submenu = speed
        menu.addItem(speedItem)

        let idle = NSMenu()
        for v in [2.0, 3.0, 5.0, 8.0] {
            let i = item("\(Int(v)) seconds", #selector(setIdle(_:)), on: abs(s.idleTimeout - v) < 0.001)
            i.representedObject = v
            idle.addItem(i)
        }
        let idleItem = NSMenuItem(title: "Fade out after", action: nil, keyEquivalent: "")
        idleItem.submenu = idle
        menu.addItem(idleItem)

        menu.addItem(.separator())
        menu.addItem(item("Show legend again", #selector(showLegend)))
        menu.addItem(item("Rebuild click heatmap from WhatPulse", #selector(rebuildHeatmap)))
        menu.addItem(item("Forget learned keys (\(ClickMode.shared.scanner.history.count))", #selector(resetHistory)))
        menu.addItem(item("Launch at login", #selector(toggleLaunchAgent), on: launchAgentInstalled))
        menu.addItem(.separator())
        menu.addItem(item("Quit Clickless", #selector(quit)))
    }

    private func item(_ title: String, _ action: Selector, on: Bool? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        if let on { i.state = on ? .on : .off }
        return i
    }

    @objc private func openAccessibility() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func toggleEnabled() { Settings.shared.enabled.toggle(); updateIcon() }

    @objc private func toggleExcluded(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var ex = Settings.shared.excluded
        if ex.contains(id) { ex.remove(id) } else { ex.insert(id) }
        Settings.shared.excluded = ex
    }

    @objc private func toggleOtherWindows() { Settings.shared.includeOtherWindows.toggle() }
    @objc private func setEscSpeed(_ sender: NSMenuItem) { Settings.shared.doubleEscInterval = sender.representedObject as? Double ?? 0.35 }
    @objc private func setIdle(_ sender: NSMenuItem) { Settings.shared.idleTimeout = sender.representedObject as? Double ?? 3 }
    @objc private func showLegend() { Settings.shared.activations = 0 }
    @objc private func rebuildHeatmap() { ClickMode.shared.rebuildHeatmap() }
    @objc private func resetHistory() { ClickMode.shared.scanner.history.reset() }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: launch at login (a LaunchAgent that restarts the app if it crashes)

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    private var launchAgentInstalled: Bool { FileManager.default.fileExists(atPath: launchAgentURL.path) }

    @objc private func toggleLaunchAgent() {
        if launchAgentInstalled {
            try? FileManager.default.removeItem(at: launchAgentURL)
            return
        }
        guard let exe = Bundle.main.executablePath else { return }
        let plist: [String: Any] = [
            "Label": launchAgentLabel,
            "ProgramArguments": [exe],
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "StandardOutPath": FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Clickless.log").path,
            "LimitLoadToSessionType": "Aqua",
        ]
        try? FileManager.default.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        (plist as NSDictionary).write(to: launchAgentURL, atomically: true)
    }
}
