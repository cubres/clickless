import ApplicationServices
import Cocoa

enum TargetKind: String {
    case window, web, menu, dock, menuBar, extras, other
}

/// Something on screen that can be clicked.
final class Target {
    let element: AXUIElement
    let pid: pid_t
    let role: String
    let subrole: String
    let label: String
    let frame: CGRect
    /// Part of the frame inside its window / scroll view; clicks and labels go here.
    var visible: CGRect
    var kind: TargetKind
    var ownerBundle = ""
    var appBundle = ""        // for Dock items: the app the tile launches
    var priority = 0.5
    var hiddenDock = false
    var running = false
    var icon: NSImage?
    var nestedInClickable = false
    let childCount: Int
    var signature = ""
    var anchor = CGPoint.zero  // AX coordinates of the label centre

    init(_ element: AXUIElement, _ info: AX.Info, kind: TargetKind, pid: pid_t) {
        self.element = element
        self.pid = pid
        role = info.role
        subrole = info.subrole
        label = info.label
        frame = info.frame
        visible = info.frame
        childCount = info.children.count
        self.kind = kind
    }

    var clickPoint: CGPoint { visible.center }
    var isTextInput: Bool {
        role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" || subrole == "AXSearchField"
    }
    var hasSubmenu: Bool { role == "AXMenuItem" && childCount > 0 }
}

struct ScanResult {
    var targets: [Target] = []
    var menuMode = false
    var region = CGRect.zero   // AX rect stretched over the keyboard
    var screen = CGRect.zero
    var scrollPoint: CGPoint?
    var frontPid: pid_t = 0
    var frontBundle = ""
    var ms = 0
}

/// Collects click targets from the Accessibility tree.
final class Scanner {
    var heatmap: ClickHeatmap
    let history: History
    var includeOtherWindows = true
    /// Testing only: scan this app as if it were frontmost.
    var forcedFront: NSRunningApplication?
    var skipOcclusion = false

    private let lock = NSLock()
    private var extrasPids: [pid_t] = []
    private var preparedPids = Set<pid_t>()
    private var iconCache: [String: NSImage] = [:]

    init(heatmap: ClickHeatmap, history: History) {
        self.heatmap = heatmap
        self.history = history
    }

    // MARK: entry point

    func scan(previous: ScanResult? = nil) -> ScanResult {
        let t0 = CFAbsoluteTimeGetCurrent()
        var r = ScanResult()
        let wins = WindowInfo.onScreen()
        let front = forcedFront ?? NSWorkspace.shared.frontmostApplication
        r.frontPid = front?.processIdentifier ?? 0
        r.frontBundle = front?.bundleIdentifier ?? ""

        // 1. An open menu wins: hints go on the menu only.
        let popups = WindowInfo.popups(wins)
        if !popups.isEmpty {
            let ts = menuTargets(popups)
            if !ts.isEmpty {
                let union = popups.map(\.bounds).reduce(CGRect.null) { $0.union($1) }
                r.screen = ScreenGeometry.axFrame(of: ScreenGeometry.screen(for: union))
                r.region = Self.expand(union, minSize: CGSize(width: r.screen.width * 0.35, height: r.screen.height * 0.35),
                                       within: r.screen)
                r.menuMode = true
                r.targets = ts
                finalize(&r, wins: nil)
                r.ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                return r
            }
        }

        // 2. Focused window, Dock, menu bar, status items and other windows, in parallel.
        let boxes = (0..<5).map { _ in Box() }
        var focusFrame = CGRect.null
        var scrollAreas: [CGRect] = []
        let group = DispatchGroup()
        let q = DispatchQueue.global(qos: .userInteractive)
        let frontPid = r.frontPid
        if let front {
            group.enter()
            q.async {
                defer { group.leave() }
                let app = AX.app(front.processIdentifier, timeout: 0.35)
                self.prepare(app, front)
                if let win = AX.element(app, kAXFocusedWindowAttribute) ?? AX.element(app, kAXMainWindowAttribute) {
                    var ctx = WalkCtx(kind: .window, pid: front.processIdentifier, deadline: CFAbsoluteTimeGetCurrent() + 0.4)
                    let wf = AX.frame(win)
                    self.walk(win, clip: wf.isNull ? .infinite : wf, depth: 0, parentClickable: false, inRow: false, ctx: &ctx)
                    boxes[0].set(ctx.targets)
                    self.lock.lock(); focusFrame = wf; scrollAreas = ctx.scrollAreas; self.lock.unlock()
                }
                boxes[1].set(self.menuBarTargets(app, pid: front.processIdentifier))
            }
        }
        group.enter(); q.async { boxes[2].set(self.dockTargets()); group.leave() }
        group.enter(); q.async { boxes[3].set(self.extrasTargets()); group.leave() }
        if includeOtherWindows {
            group.enter(); q.async { boxes[4].set(self.otherWindowTargets(wins, frontPid: frontPid)); group.leave() }
        }
        _ = group.wait(timeout: .now() + 0.7)

        lock.lock()
        let ff = focusFrame
        let areas = scrollAreas
        lock.unlock()
        r.targets = boxes.flatMap { $0.get() }
        let screen = NSScreen.screens.isEmpty ? nil : ScreenGeometry.screen(for: ff.isNull ? CGRect(x: 1, y: 1, width: 1, height: 1) : ff)
        r.screen = screen.map(ScreenGeometry.axFrame(of:)) ?? .zero
        r.region = r.screen
        if let biggest = areas.filter({ !$0.isNull && $0.area > 0 }).max(by: { $0.area < $1.area }) {
            r.scrollPoint = biggest.center
        } else if !ff.isNull {
            r.scrollPoint = ff.center
        }
        finalize(&r, wins: wins)
        r.ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
        return r
    }

    // MARK: tree walk

    private struct WalkCtx {
        var kind: TargetKind
        var pid: pid_t
        var deadline: CFAbsoluteTime
        var targets: [Target] = []
        var nodes = 0
        var actionChecks = 0
        var scrollAreas: [CGRect] = []
        var maxNodes = 6000
    }

    private static let clickable: Set<String> = [
        "AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXComboBox",
        "AXTextField", "AXTextArea", "AXDisclosureTriangle", "AXRow", "AXMenuItem", "AXMenuBarItem",
        "AXDockItem", "AXColorWell", "AXSearchField", "AXTab",
    ]
    /// Clickable only when they advertise AXPress.
    private static let maybe: Set<String> = ["AXImage", "AXStaticText", "AXCell", "AXGroup"]
    /// Do not look inside these.
    private static let leaves: Set<String> = clickable.subtracting(["AXRow"]).union([
        "AXImage", "AXStaticText", "AXSlider", "AXIncrementor", "AXLevelIndicator", "AXValueIndicator",
    ])
    private static let skip: Set<String> = [
        "AXScrollBar", "AXValueIndicator", "AXSplitter", "AXRuler", "AXGrowArea", "AXMenuBar",
        "AXProgressIndicator", "AXBusyIndicator",
    ]
    private static let clipping: Set<String> = ["AXScrollArea", "AXOutline", "AXTable", "AXList", "AXBrowser"]
    /// Inside a table row, only real controls get their own hint.
    private static let rowControls: Set<String> = [
        "AXButton", "AXCheckBox", "AXPopUpButton", "AXMenuButton", "AXLink", "AXTextField", "AXDisclosureTriangle",
    ]

    private func walk(_ e: AXUIElement, clip: CGRect, depth: Int, parentClickable: Bool, inRow: Bool, ctx: inout WalkCtx) {
        if depth > 48 || ctx.nodes >= ctx.maxNodes || CFAbsoluteTimeGetCurrent() > ctx.deadline { return }
        guard let i = AX.info(e) else { return }
        ctx.nodes += 1
        let f = i.frame
        let hasFrame = !f.isNull && f.width > 0.5 && f.height > 0.5
        if hasFrame && !f.intersects(clip) { return }
        if Self.skip.contains(i.role) { return }
        if i.role == "AXWebArea" {
            let c = hasFrame ? clip.intersection(f) : clip
            ctx.scrollAreas.append(c)
            webTargets(e, clip: c, ctx: &ctx)
            return
        }
        var isClickable = false
        if hasFrame && i.enabled {
            if Self.clickable.contains(i.role) {
                isClickable = !inRow || Self.rowControls.contains(i.role) || i.role == "AXRow"
            } else if !inRow && Self.maybe.contains(i.role) && ctx.actionChecks < 400
                        && f.width < 700 && f.area < max(clip.area * 0.25, 1) {
                ctx.actionChecks += 1
                isClickable = AX.actions(e).contains(kAXPressAction)
            }
        }
        if isClickable {
            let t = Target(e, i, kind: ctx.kind, pid: ctx.pid)
            t.nestedInClickable = parentClickable
            let v = f.intersection(clip)
            if !v.isNull && v.width >= 2 && v.height >= 2 { t.visible = v }
            ctx.targets.append(t)
        }
        if Self.leaves.contains(i.role) { return }
        var c = clip
        if hasFrame && Self.clipping.contains(i.role) {
            c = clip.intersection(f)
            if c.isNull || c.isEmpty { return }
            if i.role == "AXScrollArea" { ctx.scrollAreas.append(c) }
        }
        var kids = i.children
        if (i.role == "AXOutline" || i.role == "AXTable" || i.role == "AXList") && kids.count > 40 {
            let vis: [AXUIElement]? = AX.attr(e, "AXVisibleRows") ?? AX.attr(e, "AXVisibleChildren")
            if let vis, !vis.isEmpty { kids = vis }
        }
        let row = inRow || i.role == "AXRow"
        for k in kids {
            walk(k, clip: c, depth: depth + 1, parentClickable: parentClickable || isClickable, inRow: row, ctx: &ctx)
        }
    }

    private static let webKeys = ["AXLinkSearchKey", "AXButtonSearchKey", "AXControlSearchKey", "AXTextFieldSearchKey"]

    /// Web content: ask the engine for links and controls instead of walking the DOM.
    /// One search per kind, because engines may group results by kind rather than keep
    /// document order, and the long-page shortcut below relies on document order.
    private func webTargets(_ web: AXUIElement, clip: CGRect, ctx: inout WalkCtx) {
        let kind: TargetKind = ctx.kind == .other ? .other : .web
        var seen = Set<CFHashCode>()
        var any = false
        let hardStop = ctx.deadline + 0.25
        for key in Self.webKeys {
            let found = AX.search(web, keys: [key], limit: 3000)
            if found.isEmpty { continue }
            any = true
            let indices = found.count <= 350 ? Array(found.indices) : Self.likelyVisible(found, clip: clip)
            for idx in indices {
                let e = found[idx]
                guard seen.insert(CFHash(e)).inserted, let i = AX.info(e, children: false) else { continue }
                let f = i.frame
                guard i.enabled, !f.isNull, f.width >= 2, f.height >= 2, f.intersects(clip),
                      f.area < clip.area * 0.6 else { continue }
                let t = Target(e, i, kind: kind, pid: ctx.pid)
                let v = f.intersection(clip)
                if !v.isNull && v.width >= 2 && v.height >= 2 { t.visible = v }
                ctx.targets.append(t)
                if CFAbsoluteTimeGetCurrent() > hardStop { return }
            }
        }
        if !any {
            for k in AX.info(web)?.children ?? [] {
                walk(k, clip: clip, depth: 1, parentClickable: false, inRow: false, ctx: &ctx)
            }
        }
    }

    /// For long pages: document order roughly follows y, so sample every 25th result
    /// and only read frames near the samples that are on screen. The first 60
    /// results (headers, nav bars, often fixed) are always read.
    private static func likelyVisible(_ items: [AXUIElement], clip: CGRect) -> [Int] {
        let head = min(60, items.count)
        var out = Array(0..<head)
        let step = 25
        let band = clip.insetBy(dx: 0, dy: -clip.height * 0.5)
        var samples: [(Int, Bool)] = []
        var i = 0
        while i < items.count {
            let f = AX.frame(items[i])
            samples.append((i, !f.isNull && f.intersects(band)))
            i += step
        }
        var take = IndexSet()
        for (n, s) in samples.enumerated() where s.1 {
            let lo = n > 0 ? samples[n - 1].0 : 0
            let hi = n + 1 < samples.count ? samples[n + 1].0 : items.count
            take.insert(integersIn: lo..<hi)
        }
        out += take.filter { $0 >= head }
        return out
    }

    // MARK: menus, Dock, menu bar, status items, other windows

    private func menuTargets(_ popups: [WindowInfo]) -> [Target] {
        var out: [Target] = []
        var seen = Set<CFHashCode>()
        for w in popups {
            let app = AX.app(w.pid, timeout: 0.3)
            var container: AXUIElement?
            for fy in [0.5, 0.2, 0.8] {
                let p = CGPoint(x: w.bounds.midX, y: w.bounds.minY + w.bounds.height * fy)
                guard let hit = AX.hitTest(app, p) else { continue }
                var cur: AXUIElement? = hit
                var steps = 0
                var best: AXUIElement?
                while let c = cur, steps < 10 {
                    guard let ci = AX.info(c, children: false) else { break }
                    if ci.role == "AXMenu" { best = c; break }
                    if ci.role == "AXWindow" || ci.role == "AXApplication" { best = best ?? c; break }
                    if !ci.frame.isNull && Self.overlap(ci.frame, w.bounds) > 0.8 { best = c }
                    cur = AX.element(c, kAXParentAttribute)
                    steps += 1
                }
                if let best { container = best; break }
            }
            guard let container, seen.insert(CFHash(container)).inserted else { continue }
            var ctx = WalkCtx(kind: .menu, pid: w.pid, deadline: CFAbsoluteTimeGetCurrent() + 0.3)
            walk(container, clip: w.bounds.insetBy(dx: -2, dy: -2), depth: 0, parentClickable: false, inRow: false, ctx: &ctx)
            out += ctx.targets
        }
        return out
    }

    private func dockTargets() -> [Target] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [] }
        let app = AX.app(dock.processIdentifier, timeout: 0.25)
        var out: [Target] = []
        for list in AX.info(app)?.children ?? [] {
            guard let li = AX.info(list), li.role == "AXList" else { continue }
            for item in li.children {
                guard let i = AX.info(item, children: false), i.role == "AXDockItem",
                      i.subrole != "AXSeparatorDockItem", !i.frame.isNull, i.frame.width > 4 else { continue }
                let t = Target(item, i, kind: .dock, pid: dock.processIdentifier)
                if let url: URL = AX.attr(item, "AXURL") {
                    t.appBundle = Bundle(url: url)?.bundleIdentifier ?? ""
                    t.icon = icon(for: url.path)
                }
                t.running = (AX.attr(item, "AXIsApplicationRunning") as Bool?) ?? false
                t.hiddenDock = ScreenGeometry.screen(containing: CGPoint(x: i.frame.midX, y: i.frame.minY + 3)) == nil
                out.append(t)
            }
        }
        return out
    }

    private func menuBarTargets(_ app: AXUIElement, pid: pid_t) -> [Target] {
        guard let bar = AX.element(app, kAXMenuBarAttribute), let bi = AX.info(bar) else { return [] }
        return bi.children.compactMap { item in
            guard let i = AX.info(item, children: false), i.role == "AXMenuBarItem", i.enabled,
                  !i.frame.isNull, i.frame.width > 2 else { return nil }
            return Target(item, i, kind: .menuBar, pid: pid)
        }
    }

    /// Status items live in each owner's AXExtrasMenuBar. The owner list is refreshed in the background.
    private func extrasTargets() -> [Target] {
        lock.lock(); let pids = extrasPids; lock.unlock()
        var out: [Target] = []
        for pid in pids {
            let app = AX.app(pid, timeout: 0.1)
            guard let bar = AX.element(app, "AXExtrasMenuBar"), let bi = AX.info(bar) else { continue }
            for item in bi.children {
                guard let i = AX.info(item, children: false), !i.frame.isNull, i.frame.width > 2,
                      ScreenGeometry.screen(containing: i.frame.center) != nil else { continue }
                out.append(Target(item, i, kind: .extras, pid: pid))
            }
        }
        return out
    }

    func refreshExtrasOwners() {
        let apps = NSWorkspace.shared.runningApplications.filter { $0.processIdentifier != getpid() }
        var found = [pid_t?](repeating: nil, count: apps.count)
        let lockFound = NSLock()
        DispatchQueue.concurrentPerform(iterations: apps.count) { n in
            let pid = apps[n].processIdentifier
            let app = AX.app(pid, timeout: 0.08)
            if let bar = AX.element(app, "AXExtrasMenuBar"), (AX.info(bar)?.children.isEmpty == false) {
                lockFound.lock(); found[n] = pid; lockFound.unlock()
            }
        }
        lock.lock(); extrasPids = found.compactMap { $0 }; lock.unlock()
    }

    private func otherWindowTargets(_ wins: [WindowInfo], frontPid: pid_t) -> [Target] {
        let normal = wins.filter { $0.layer == 0 && $0.alpha > 0.05 && $0.bounds.width > 120 && $0.bounds.height > 80 }
        var out: [Target] = []
        var taken = 0
        for (n, w) in normal.enumerated() where w.pid != frontPid && taken < 3 {
            let above = normal[..<n]
            guard Self.visibleFraction(w.bounds, above: above.map(\.bounds)) > 0.15 else { continue }
            let app = AX.app(w.pid, timeout: 0.15)
            guard let axWins: [AXUIElement] = AX.attr(app, kAXWindowsAttribute),
                  let match = axWins.first(where: {
                      let f = AX.frame($0)
                      return abs(f.minX - w.bounds.minX) < 4 && abs(f.minY - w.bounds.minY) < 4 && abs(f.width - w.bounds.width) < 4
                  }) else { continue }
            prepare(app, NSRunningApplication(processIdentifier: w.pid))
            var ctx = WalkCtx(kind: .other, pid: w.pid, deadline: CFAbsoluteTimeGetCurrent() + 0.15)
            walk(match, clip: w.bounds, depth: 0, parentClickable: false, inRow: false, ctx: &ctx)
            out += ctx.targets
            taken += 1
        }
        return out
    }

    // MARK: app preparation

    private static let chromium: Set<String> = [
        "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser",
        "com.vivaldi.Vivaldi", "org.chromium.Chromium", "com.operasoftware.Opera",
    ]

    /// Chromium and Electron only build their accessibility tree when asked.
    func prepare(_ app: AXUIElement, _ running: NSRunningApplication?) {
        guard let running else { return }
        lock.lock()
        let fresh = preparedPids.insert(running.processIdentifier).inserted
        lock.unlock()
        guard fresh else { return }
        let path = running.bundleURL?.path ?? ""
        let electron = FileManager.default.fileExists(atPath: path + "/Contents/Frameworks/Electron Framework.framework")
        let chrome = Self.chromium.contains(running.bundleIdentifier ?? "")
        if electron || chrome { AX.set(app, "AXManualAccessibility", kCFBooleanTrue) }
        if chrome { AX.set(app, "AXEnhancedUserInterface", kCFBooleanTrue) }
    }

    func prepare(_ running: NSRunningApplication) {
        prepare(AX.app(running.processIdentifier, timeout: 0.3), running)
    }

    // MARK: scoring

    private func finalize(_ r: inout ScanResult, wins: [WindowInfo]?) {
        var bundles: [pid_t: String] = [:]
        func bundle(_ pid: pid_t) -> String {
            if let b = bundles[pid] { return b }
            let b = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid"
            bundles[pid] = b
            return b
        }
        if let wins, !skipOcclusion {
            let occluders = wins.filter { $0.layer >= 0 && $0.layer < 20 && $0.alpha > 0.05 }
            r.targets = r.targets.filter { t in
                guard t.kind == .window || t.kind == .web || t.kind == .other else { return true }
                guard let top = occluders.first(where: { $0.bounds.contains(t.clickPoint) }) else { return true }
                return top.pid == t.pid
            }
        }
        let screen = r.screen
        r.targets = r.targets.filter { $0.hiddenDock || ScreenGeometry.screen(containing: $0.clickPoint) != nil }
        for t in r.targets {
            t.ownerBundle = bundle(t.pid)
            t.signature = signature(t, screen: screen)
            t.anchor = anchor(t, screen: screen)
            t.priority = priority(t, screen: screen)
        }
        Self.applyCrowding(r.targets, screenWidth: screen.width)
        // In a browser or web app, the page matters more than the window chrome around it.
        if r.targets.filter({ $0.kind == .web }).count >= 8 {
            for t in r.targets where t.kind == .window { t.priority *= 0.88 }
        }
        r.targets.sort { $0.priority > $1.priority }
        var kept: [Target] = []
        for t in r.targets {
            let dup = kept.contains { k in
                hypot(k.clickPoint.x - t.clickPoint.x, k.clickPoint.y - t.clickPoint.y) < 5
                    || hypot(k.anchor.x - t.anchor.x, k.anchor.y - t.anchor.y) < 7
            }
            if !dup { kept.append(t) }
        }
        r.targets = kept
    }

    /// A long horizontal strip of similar items (bookmarks bar, tab strip, status icons, a
    /// site's nav bar) shares its clicks between many items, so each one counts for less.
    static func applyCrowding(_ targets: [Target], screenWidth: CGFloat) {
        let sorted = targets.filter { !$0.hiddenDock }.sorted { $0.clickPoint.y < $1.clickPoint.y }
        var strip: [Target] = []
        func flush() {
            defer { strip = [] }
            guard strip.count >= 9 else { return }
            let span = (strip.map(\.visible.maxX).max() ?? 0) - (strip.map(\.visible.minX).min() ?? 0)
            guard span > screenWidth * 0.35 else { return }
            let f = sqrt(8 / Double(strip.count))
            for t in strip { t.priority *= f }
        }
        for t in sorted {
            if let last = strip.last, abs(last.clickPoint.y - t.clickPoint.y) <= 4,
               abs(last.visible.height - t.visible.height) <= 8, last.kind == t.kind {
                strip.append(t)
            } else {
                flush()
                strip = [t]
            }
        }
        flush()
    }

    private func signature(_ t: Target, screen: CGRect) -> String {
        let owner = t.kind == .dock ? "dock" : t.ownerBundle
        var where_ = ""
        if t.label.isEmpty, screen.width > 0 {
            let nx = Int((t.clickPoint.x - screen.minX) / screen.width * 16)
            let ny = Int((t.clickPoint.y - screen.minY) / screen.height * 16)
            where_ = "@\(nx),\(ny)"
        }
        return "\(owner)|\(t.kind.rawValue)|\(t.role)|\(t.subrole)|\(t.label.prefix(48))\(where_)"
    }

    private func anchor(_ t: Target, screen: CGRect) -> CGPoint {
        let f = t.hiddenDock ? t.frame : t.visible
        if t.hiddenDock {
            let s = ScreenGeometry.screen(containing: CGPoint(x: f.midX, y: f.minY - 10)).map(ScreenGeometry.axFrame(of:)) ?? screen
            return CGPoint(x: f.midX, y: s.maxY - 17)
        }
        if t.role == "AXMenuItem" { return CGPoint(x: f.minX - 11, y: f.midY) }   // sticks out left of the menu
        // Text links: label hangs off the left edge so the words stay readable.
        if (t.role == "AXLink" || t.role == "AXStaticText") && f.width > 40 { return CGPoint(x: f.minX - 3, y: f.midY) }
        // Other wide things (rows, fields, wide buttons, tabs): label in the left padding.
        if f.width > 90 { return CGPoint(x: f.minX + 14, y: f.midY) }
        return f.center
    }

    private static let roleWeight: [String: Double] = [
        "AXLink": 1, "AXButton": 1, "AXMenuItem": 1, "AXRadioButton": 0.95, "AXTab": 1, "AXPopUpButton": 0.9,
        "AXMenuButton": 0.9, "AXTextField": 1, "AXTextArea": 1, "AXComboBox": 0.95, "AXCheckBox": 0.85,
        "AXRow": 0.85, "AXDockItem": 1, "AXMenuBarItem": 1, "AXDisclosureTriangle": 0.6,
    ]
    private static let kindWeight: [TargetKind: Double] = [
        .window: 1, .web: 1, .menu: 1, .dock: 0.62, .menuBar: 0.4, .extras: 0.32, .other: 0.5,
    ]

    private func priority(_ t: Target, screen: CGRect) -> Double {
        var p = (Self.roleWeight[t.role] ?? 0.6) * (Self.kindWeight[t.kind] ?? 0.5)
        if t.subrole == "AXTabButton" { p = max(p, 0.95 * (Self.kindWeight[t.kind] ?? 1)) }
        if screen.width > 0 && t.kind != .menu {
            var n = CGPoint(x: (t.clickPoint.x - screen.minX) / screen.width, y: (t.clickPoint.y - screen.minY) / screen.height)
            // The bottom strip of the heatmap is Dock clicks; it says nothing about page content there.
            if t.hiddenDock || t.kind == .dock { n.y = 0.97 } else { n.y = min(n.y, 0.9) }
            // Your WhatPulse click heatmap: places you never click rank low.
            p *= 0.3 + 0.7 * sqrt(max(0, min(1, heatmap.density(atNormalized: n))))
        }
        let f = t.frame
        if min(f.width, f.height) < 10 { p *= 0.75 }
        if t.nestedInClickable && max(f.width, f.height) < 28 { p *= 0.55 }
        if ["AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"].contains(t.subrole) { p *= 0.5 }
        if t.isTextInput { p *= 1.15 }   // search boxes and inputs are what keyboard users want
        if t.kind == .dock {
            p *= 0.65 + 0.35 * (heatmap.appUsage[t.appBundle] ?? 0)
            if t.running { p += 0.05 }
        }
        p += 0.35 * history.boost(t.signature)
        return max(0.01, min(1, p))
    }

    // MARK: utilities

    private func icon(for path: String) -> NSImage {
        lock.lock(); defer { lock.unlock() }
        if let i = iconCache[path] { return i }
        let i = NSWorkspace.shared.icon(forFile: path)
        iconCache[path] = i
        return i
    }

    static func expand(_ r: CGRect, minSize: CGSize, within s: CGRect) -> CGRect {
        var out = r
        if out.width < minSize.width { out = out.insetBy(dx: -(minSize.width - out.width) / 2, dy: 0) }
        if out.height < minSize.height { out = out.insetBy(dx: 0, dy: -(minSize.height - out.height) / 2) }
        let clipped = out.intersection(s)
        return clipped.isNull || clipped.isEmpty ? r : clipped
    }

    static func overlap(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        return Double(i.area / max(a.area, b.area, 1))
    }

    /// Fraction of `r` not covered by windows above it (5x5 sampling).
    static func visibleFraction(_ r: CGRect, above: [CGRect]) -> Double {
        var visible = 0
        for gx in 0..<5 {
            for gy in 0..<5 {
                let p = CGPoint(x: r.minX + r.width * (Double(gx) + 0.5) / 5, y: r.minY + r.height * (Double(gy) + 0.5) / 5)
                if !above.contains(where: { $0.contains(p) }) { visible += 1 }
            }
        }
        return Double(visible) / 25
    }
}

/// Lock-protected result slot for one parallel scan job.
private final class Box {
    private let lock = NSLock()
    private var value: [Target] = []
    func set(_ v: [Target]) { lock.lock(); value = v; lock.unlock() }
    func get() -> [Target] { lock.lock(); defer { lock.unlock() }; return value }
}
