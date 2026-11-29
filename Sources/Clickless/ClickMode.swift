import ApplicationServices
import Cocoa

/// The click-mode state machine: scan, assign keys, draw, act, rescan.
final class ClickMode {
    static let shared = ClickMode()

    private(set) var active = false
    let scanner: Scanner
    private let overlay = Overlay()
    private let scanQueue = DispatchQueue(label: "clickless.scan", qos: .userInteractive)

    private var result = ScanResult()
    private var pages: [[Hint]] = []
    private var page = 0
    private var current: [Int: Target] = [:]     // key index -> target on the visible page
    private var sessionKeys: [String: Int] = [:]  // signature -> key, keeps keys stable between rescans
    private var scanGeneration = 0
    private var scanning = false
    private var queuedKey: (index: Int, flags: CGEventFlags, time: CFAbsoluteTime, expect: String?)?
    /// After a click the labels still show the old screen until the next scan lands.
    private var awaitingRescan = false
    private var pendingFull = false
    private var resetPage = true
    private var lastPress: (index: Int, point: CGPoint, right: Bool, flags: CGEventFlags, time: CFAbsoluteTime)?
    private var idleTimer: Timer?
    private var observer: AXObserver?
    private var observedPid: pid_t = 0
    private var showLegend = false
    private var presentedOnce = false
    private var modifiers: CGEventFlags = []

    private init() {
        let heat = ClickHeatmap.load(
            cacheURL: Settings.supportDir.appendingPathComponent("heatmap.json"),
            dbURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/WhatPulse/whatpulse.db"))
        scanner = Scanner(heatmap: heat, history: History(url: Settings.supportDir.appendingPathComponent("history.json")))
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] n in
            if let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.scanQueue.async { self?.scanner.prepare(app) }
            }
            guard let self, self.active else { return }
            self.observeFrontApp()
            self.rescan(after: 0.12)
        }
    }

    func rebuildHeatmap() {
        let cache = Settings.supportDir.appendingPathComponent("heatmap.json")
        try? FileManager.default.removeItem(at: cache)
        scanQueue.async {
            let heat = ClickHeatmap.load(cacheURL: cache, dbURL: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/WhatPulse/whatpulse.db"))
            self.scanner.heatmap = heat
        }
    }

    // MARK: enter / exit

    func enter() {
        guard !active else { rescan(after: 0); return }
        active = true
        sessionKeys = [:]
        page = 0
        lastPress = nil
        queuedKey = nil
        presentedOnce = false
        awaitingRescan = false
        resetPage = true
        Settings.shared.activations += 1
        showLegend = Settings.shared.activations <= 25
        scanner.includeOtherWindows = Settings.shared.includeOtherWindows
        FnKeyMode.useStandardKeys()
        overlay.begin()
        overlay.setHUD("Click mode", on: ScreenGeometry.axFrame(of: NSScreen.main ?? NSScreen.screens[0]))
        observeFrontApp()
        resetIdle()
        rescan(after: 0)
    }

    func exit(animated: Bool = true) {
        guard active else { return }
        active = false
        scanGeneration += 1
        idleTimer?.invalidate()
        idleTimer = nil
        stopObserving()
        FnKeyMode.restore()
        overlay.hide(animated: animated)
        current = [:]
        pages = []
        scanner.history.save()
    }

    private func resetIdle() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: Settings.shared.idleTimeout, repeats: false) { [weak self] _ in
            self?.exit(animated: true)
        }
    }

    // MARK: keys (called on the main thread from the event tap)

    func keyActivity() { resetIdle() }

    func hintKey(_ index: Int, flags: CGEventFlags) {
        resetIdle()
        let now = CFAbsoluteTimeGetCurrent()
        // Same key again quickly: double-click on the same spot (the hints are already gone).
        if let last = lastPress, last.index == index, now - last.time < NSEvent.doubleClickInterval, !last.right {
            lastPress = nil
            Actions.click(at: last.point, flags: last.flags, clickState: 2)
            rescan(after: 0.25)
            return
        }
        // Before the first labels of this session appear: keep the key (typed from memory,
        // keys are sticky) and apply it to the labels when they arrive.
        if !presentedOnce { queuedKey = (index, flags, now, nil); return }
        guard let t = current[index] else { Self.log("hintKey \(index): no label"); return }
        // The labels still show the screen from before the last click: act once the refresh
        // confirms this key still points at the same thing, otherwise drop it.
        if awaitingRescan || scanning {
            queuedKey = (index, flags, now, t.signature)
            return
        }
        activate(t, key: index, flags: flags)
    }

    static let debug = ProcessInfo.processInfo.environment["CLICKLESS_DEBUG"] != nil
    static func log(_ s: @autoclosure () -> String) {
        if debug { FileHandle.standardError.write((s() + "\n").data(using: .utf8)!) }
    }

    private func activate(_ t: Target, key: Int, flags: CGEventFlags) {
        Self.log("activate key=\(key) \(t.kind.rawValue) \(t.role) '\(t.label)' at \(t.clickPoint) flags=\(flags.rawValue) submenu=\(t.hasSubmenu)")
        scanner.history.record(t.signature, key: key)
        overlay.flash(key)
        awaitingRescan = true
        resetPage = true
        scanGeneration += 1   // results of scans started before this click are stale
        let right = flags.contains(.maskControl)
        let mods = Actions.clickFlags(flags)
        let p = t.clickPoint
        lastPress = (key, p, right, mods, CFAbsoluteTimeGetCurrent())

        if right {
            if t.kind == .dock || t.hiddenDock || t.kind == .extras || t.kind == .menuBar {
                Actions.perform(t.element, "AXShowMenu") { Actions.click(at: p, right: true) }
            } else {
                Actions.click(at: p, right: true)
            }
        } else if t.hasSubmenu {
            Actions.hover(p)                      // submenus open on hover
            Actions.perform(t.element, kAXPressAction)
        } else if t.kind == .dock || t.hiddenDock || (t.kind == .menu && t.role == "AXMenuItem")
                    || t.kind == .menuBar || t.kind == .extras {
            Actions.perform(t.element, kAXPressAction) { Actions.click(at: p, flags: mods) }
        } else {
            Actions.click(at: p, flags: mods)
        }

        // Clicking into a text field means you want to type: leave click mode.
        if t.isTextInput && !right && mods.isEmpty {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { self.exit(animated: true) }
            return
        }
        rescan(after: t.kind == .menuBar || t.role == "AXPopUpButton" || t.role == "AXMenuButton" || right ? 0.3 : 0.22)
        let gen = scanGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { [weak self] in
            guard let self, self.active, self.scanGeneration == gen else { return }
            self.rescan(after: 0, onlyIfChanged: true)   // pages that finish loading
        }
    }

    func nextPage() {
        resetIdle()
        guard pages.count > 1 else { rescan(after: 0); return }
        page = (page + 1) % pages.count
        present()
    }

    func scroll(_ code: Int64, flags: CGEventFlags) {
        resetIdle()
        let bigStep = flags.contains(.maskShift)
        let area = result.scrollPoint
        let h = result.screen.height > 0 ? result.screen.height : 900
        let dy = Int(bigStep ? h * 0.8 : max(90, h * 0.22))
        let dx = Int(bigStep ? 600 : 160)
        switch code {
        case 125: Actions.scroll(dx: 0, dy: -dy, at: area)   // down
        case 126: Actions.scroll(dx: 0, dy: dy, at: area)    // up
        case 123: Actions.scroll(dx: dx, dy: 0, at: area)    // left
        case 124: Actions.scroll(dx: -dx, dy: 0, at: area)   // right
        default: return
        }
        overlay.clearHints()
        current = [:]
        awaitingRescan = true
        resetPage = true
        rescan(after: 0.3)
    }

    var showingMenu: Bool { active && result.menuMode }

    /// A key we did not use went through to the app; the screen may change.
    func passthrough(rescanAfter delay: Double = 0.3) {
        resetIdle()
        rescan(after: delay, onlyIfChanged: true)
    }

    func modifiersChanged(_ flags: CGEventFlags) {
        let m = flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift])
        guard m != modifiers else { return }
        modifiers = m
        overlay.setModifiers(m)
    }

    // MARK: scanning

    private var pendingRescan: DispatchWorkItem?

    func rescan(after delay: Double, onlyIfChanged: Bool = false) {
        guard active else { return }
        // A full rescan is already on its way (after a click): it covers this one.
        if onlyIfChanged && pendingFull { return }
        pendingRescan?.cancel()
        pendingFull = !onlyIfChanged
        let work = DispatchWorkItem { [weak self] in
            self?.pendingFull = false
            self?.startScan(onlyIfChanged: onlyIfChanged)
        }
        pendingRescan = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func startScan(onlyIfChanged: Bool) {
        guard active else { return }
        scanGeneration += 1
        let gen = scanGeneration
        scanning = !onlyIfChanged
        scanQueue.async { [weak self] in
            guard let self else { return }
            let r = self.scanner.scan()
            DispatchQueue.main.async {
                guard self.active, gen == self.scanGeneration else { return }
                self.scanning = false
                if !(onlyIfChanged && Self.sameTargets(r, self.result)) { self.apply(r) }
                self.settle()
            }
        }
    }

    private static func sameTargets(_ a: ScanResult, _ b: ScanResult) -> Bool {
        guard a.menuMode == b.menuMode, a.targets.count == b.targets.count else { return false }
        let key = { (t: Target) in "\(t.signature)@\(Int(t.visible.minX / 3)),\(Int(t.visible.minY / 3))" }
        return Set(a.targets.map(key)) == Set(b.targets.map(key))
    }

    /// After a scan: the labels are current again; run a key pressed in the meantime if its
    /// label still means the same element.
    private func settle() {
        awaitingRescan = false
        guard let q = queuedKey else { return }
        queuedKey = nil
        guard CFAbsoluteTimeGetCurrent() - q.time < 1.5, let t = current[q.index] else { return }
        if let expect = q.expect, expect != t.signature {
            Self.log("queued key \(q.index) dropped: label now means something else")
            return
        }
        activate(t, key: q.index, flags: q.flags)
    }

    private func apply(_ r: ScanResult) {
        result = r
        pages = Self.assign(r, sessionKeys: sessionKeys, history: scanner.history)
        sessionKeys = [:]
        for p in pages { for h in p { sessionKeys[h.target.signature] = h.key.index } }
        if resetPage || page >= pages.count { page = 0 }
        resetPage = false
        present()
    }

    private func present() {
        let first = !presentedOnce
        presentedOnce = true
        let hints = pages.isEmpty ? [] : pages[page]
        current = Dictionary(hints.map { ($0.key.index, $0.target) }, uniquingKeysWith: { a, _ in a })
        overlay.show(hints, page: page, pages: pages.count, legend: showLegend, menuMode: result.menuMode,
                     focusScreen: result.screen, pop: first)
        Self.log("present page \(page + 1)/\(pages.count) hints=\(hints.count)")
        if ProcessInfo.processInfo.environment["CLICKLESS_DEBUG"] != nil { debugDump(hints) }
    }

    /// CLICKLESS_DEBUG=1: write the visible hints to debug-hints.txt (used by the test scripts).
    private func debugDump(_ hints: [Hint]) {
        var lines = ["front=\(result.frontBundle) menu=\(result.menuMode) page=\(page + 1)/\(pages.count) targets=\(result.targets.count) scan=\(result.ms)ms"]
        for h in hints.sorted(by: { $0.key.index < $1.key.index }) {
            let t = h.target
            lines.append("\(h.key.label)\t\(h.key.keyCode)\t\(t.kind.rawValue)\t\(t.role)\t\(Int(t.clickPoint.x)),\(Int(t.clickPoint.y))\t\(String(format: "%.2f", t.priority))\t\(t.label.prefix(50))")
        }
        try? lines.joined(separator: "\n").write(to: Settings.supportDir.appendingPathComponent("debug-hints.txt"), atomically: true, encoding: .utf8)
    }

    /// Maps the scan onto the keyboard: screen position -> key position, then optimal assignment.
    static func assign(_ r: ScanResult, sessionKeys: [String: Int], history: History) -> [[Hint]] {
        let keys = Keyboard.keys
        guard !r.targets.isEmpty, r.region.width > 0, r.region.height > 0 else { return [] }
        let region = r.region
        let points = r.targets.map { t in t.hiddenDock ? CGPoint(x: t.frame.midX, y: region.maxY) : t.anchor }
        // Vertical position is half screen position, half rank among the targets, so a
        // crowded strip (toolbars, bookmarks) cannot take every key of the top rows.
        let order = points.indices.sorted { points[$0].y < points[$1].y }
        var rank = [Double](repeating: 0, count: points.count)
        for (n, i) in order.enumerated() { rank[i] = points.count > 1 ? Double(n) / Double(points.count - 1) : 0.5 }
        let cands = r.targets.indices.map { i -> AssignCandidate in
            let a = points[i]
            let nx = min(1, max(0, (a.x - region.minX) / region.width))
            let ny = min(1, max(0, (a.y - region.minY) / region.height))
            let y = 0.5 * ny + 0.5 * rank[i]
            let t = r.targets[i]
            return AssignCandidate(position: CGPoint(x: 1.0 + nx * 12.5, y: y * 4.0), priority: t.priority,
                                   preferredKey: sessionKeys[t.signature] ?? history.preferredKey(t.signature))
        }
        let akeys = keys.map { AssignKey(position: $0.position) }
        var w = AssignWeights()
        w.priority = 22
        w.sticky = 6        // a label keeps its key across rescans unless that costs a lot
        let pages = Assigner.assign(cands, keys: akeys, weights: w)
        return pages.map { page in
            page.map { Hint(key: keys[$0.value], target: r.targets[$0.key]) }
        }.filter { !$0.isEmpty }
    }

    // MARK: AX notifications (menus opening, windows appearing, pages loading)

    private func observeFrontApp() {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, pid != observedPid else { return }
        stopObserving()
        var obs: AXObserver?
        guard AXObserverCreate(pid, { _, _, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<ClickMode>.fromOpaque(refcon).takeUnretainedValue()
            me.rescan(after: 0.08, onlyIfChanged: true)
        }, &obs) == .success, let obs else { return }
        let app = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXFocusedWindowChangedNotification,
                  kAXWindowCreatedNotification, kAXSheetCreatedNotification, "AXLoadComplete"] {
            AXObserverAddNotification(obs, app, n as CFString, refcon)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        observer = obs
        observedPid = pid
    }

    private func stopObserving() {
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode) }
        observer = nil
        observedPid = 0
    }
}
