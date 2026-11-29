import Cocoa
import QuartzCore

struct Hint {
    let key: HintKey
    let target: Target
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Transparent, click-through panels (one per screen) that draw the key labels.
final class Overlay {
    private struct Surface {
        let screen: NSScreen
        let axFrame: CGRect
        let panel: NSPanel
        let root: CALayer
    }

    private var surfaces: [Surface] = []
    private struct Shown {
        let layer: CALayer
        var hint: Hint
        var rect: CGRect
        let surface: Int
    }

    private var hintLayers: [Int: Shown] = [:]
    private var hudText = ""
    private var hud: CALayer?
    private var shown = false
    private var generation = 0
    private var tint = NSColor(calibratedWhite: 0.11, alpha: 1)

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.rebuild()
        }
    }

    private func rebuild() {
        let wasShown = shown
        surfaces.forEach { $0.panel.orderOut(nil) }
        surfaces = []
        hintLayers = [:]
        hud = nil
        if wasShown { ensureSurfaces(); surfaces.forEach { $0.panel.orderFrontRegardless() } }
    }

    private func ensureSurfaces() {
        guard surfaces.isEmpty else { return }
        surfaces = NSScreen.screens.map { s in
            let panel = OverlayPanel(contentRect: s.frame, styleMask: [.borderless, .nonactivatingPanel],
                                     backing: .buffered, defer: false)
            panel.setFrame(s.frame, display: false)
            panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.assistiveTechHighWindow)))
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            let view = NSView(frame: NSRect(origin: .zero, size: s.frame.size))
            let root = CALayer()
            root.frame = view.bounds
            view.layer = root
            view.wantsLayer = true
            panel.contentView = view
            return Surface(screen: s, axFrame: ScreenGeometry.axFrame(of: s), panel: panel, root: root)
        }
    }

    /// AX rect (top-left origin) -> layer rect inside the surface (bottom-left origin).
    private func local(_ r: CGRect, _ s: Surface) -> CGRect {
        CGRect(x: r.minX - s.axFrame.minX, y: s.axFrame.maxY - r.maxY, width: r.width, height: r.height)
    }

    private func surface(for p: CGPoint) -> Surface? {
        surfaces.first { $0.axFrame.contains(p) } ?? surfaces.first
    }

    // MARK: public

    /// Shows the panels right away (before the first scan finishes).
    func begin() {
        generation += 1
        ensureSurfaces()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        surfaces.forEach { $0.root.opacity = 1 }
        CATransaction.commit()
        if !shown { surfaces.forEach { $0.panel.orderFrontRegardless() } }
        shown = true
    }

    /// Updates the labels in place: a label whose key and look are unchanged stays put (or
    /// just moves), only new labels fade in, removed ones disappear. No full redraw, so
    /// rescans after a click do not blink. `pop` adds the scale-in used when click mode opens.
    func show(_ hints: [Hint], page: Int, pages: Int, legend: Bool, menuMode: Bool, focusScreen: CGRect, pop: Bool) {
        begin()
        var placed: [CGRect] = []
        var desired: [(Hint, CGRect, Int, CGSize)] = []
        let sorted = hints.sorted { ($0.target.anchor.y, $0.target.anchor.x) < ($1.target.anchor.y, $1.target.anchor.x) }
        for h in sorted {
            let size = Self.labelSize(h.key.label, icon: h.target.hiddenDock)
            var rect = CGRect(x: h.target.anchor.x - size.width / 2, y: h.target.anchor.y - size.height / 2,
                              width: size.width, height: size.height)
            guard let si = surfaceIndex(for: rect.center) else { continue }
            let s = surfaces[si]
            rect = Self.clamp(rect, to: s.axFrame.insetBy(dx: 2, dy: 2))
            var tries = 0
            while tries < 6, let other = placed.first(where: { $0.insetBy(dx: 1, dy: 1).intersects(rect) }) {
                rect.origin.x = other.maxX + 2
                if rect.maxX > s.axFrame.maxX - 2 { rect.origin.x = other.minX; rect.origin.y = other.maxY + 2 }
                tries += 1
            }
            placed.append(rect)
            desired.append((h, rect, si, size))
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var next: [Int: Shown] = [:]
        var fresh: [CALayer] = []
        for (h, rect, si, size) in desired {
            let s = surfaces[si]
            if var old = hintLayers.removeValue(forKey: h.key.index) {
                let sameLook = old.surface == si && old.hint.target.hiddenDock == h.target.hiddenDock
                    && (!h.target.hiddenDock || old.hint.target.appBundle == h.target.appBundle)
                if sameLook {
                    if old.rect != rect { old.layer.frame = local(rect, s); old.rect = rect }
                    old.hint = h
                    next[h.key.index] = old
                    continue
                }
                old.layer.removeFromSuperlayer()
            }
            let layer = makeLayer(h, size: size, on: s)
            layer.frame = local(rect, s)
            s.root.addSublayer(layer)
            fresh.append(layer)
            next[h.key.index] = Shown(layer: layer, hint: h, rect: rect, surface: si)
        }
        hintLayers.values.forEach { $0.layer.removeFromSuperlayer() }
        hintLayers = next
        CATransaction.commit()
        for layer in fresh {
            let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 0; a.toValue = 1; a.duration = pop ? 0.12 : 0.09
            layer.add(a, forKey: "in")
            if pop {
                let b = CABasicAnimation(keyPath: "transform.scale"); b.fromValue = 0.82; b.toValue = 1; b.duration = 0.14
                b.timingFunction = CAMediaTimingFunction(name: .easeOut)
                layer.add(b, forKey: "pop")
            }
        }

        var first: [String] = []
        if menuMode { first.append("Menu") }
        if pages > 1 { first.append("page \(page + 1) of \(pages) · space for more") }
        if hints.isEmpty { first.append("Nothing to click here") }
        var lines = first.isEmpty ? [] : [first.joined(separator: " · ")]
        if legend {
            lines.append("⌘ new tab   ⌃ right-click   ⇧ ⌥ as with the mouse")
            lines.append("same key twice: double-click   ↑↓←→ scroll   esc: done")
        }
        setHUD(lines.joined(separator: "\n"), on: focusScreen)
    }

    private func makeLayer(_ h: Hint, size: CGSize, on s: Surface) -> CALayer {
        let layer = CALayer()
        layer.contents = Self.labelImage(h.key.label, icon: h.target.hiddenDock ? h.target.icon : nil, tint: tint).0
        layer.contentsScale = s.screen.backingScaleFactor
        layer.contentsGravity = .resize
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.3
        layer.shadowRadius = 2
        layer.shadowOffset = CGSize(width: 0, height: -1)
        layer.shadowPath = CGPath(roundedRect: CGRect(origin: .zero, size: size), cornerWidth: 5.5, cornerHeight: 5.5, transform: nil)
        return layer
    }

    private func surfaceIndex(for p: CGPoint) -> Int? {
        surfaces.firstIndex { $0.axFrame.contains(p) } ?? (surfaces.isEmpty ? nil : 0)
    }

    func setHUD(_ text: String, on focusScreen: CGRect) {
        if text == hudText && (hud != nil || text.isEmpty) { return }
        hudText = text
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hud?.removeFromSuperlayer()
        hud = nil
        if !text.isEmpty, let s = surface(for: focusScreen.isEmpty ? .zero : focusScreen.center) {
            let (image, size) = Self.hudImage(text)
            let layer = CALayer()
            layer.contents = image
            layer.contentsScale = s.screen.backingScaleFactor
            layer.frame = CGRect(x: 14, y: 14, width: size.width, height: size.height)
            s.root.addSublayer(layer)
            hud = layer
        }
        CATransaction.commit()
    }

    /// Recolours the labels while a modifier is held, so it is clear what a press will do.
    func setModifiers(_ flags: CGEventFlags) {
        let t: NSColor
        if flags.contains(.maskControl) { t = .systemOrange }
        else if flags.contains(.maskCommand) { t = .systemBlue }
        else if flags.contains(.maskAlternate) { t = .systemGreen }
        else if flags.contains(.maskShift) { t = .systemPurple }
        else { t = NSColor(calibratedWhite: 0.11, alpha: 1) }
        guard t != tint else { return }
        tint = t
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (_, v) in hintLayers {
            v.layer.contents = Self.labelImage(v.hint.key.label, icon: v.hint.target.hiddenDock ? v.hint.target.icon : nil, tint: t).0
        }
        CATransaction.commit()
    }

    /// A short pulse on the pressed label. Everything else stays where it is; the rescan
    /// that follows only changes what actually changed.
    func flash(_ keyIndex: Int) {
        guard let v = hintLayers[keyIndex] else { return }
        let s = CABasicAnimation(keyPath: "transform.scale")
        s.fromValue = 1; s.toValue = 1.3; s.duration = 0.09; s.autoreverses = true
        s.timingFunction = CAMediaTimingFunction(name: .easeOut)
        v.layer.add(s, forKey: "pulse")
    }

    func clearHints() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        hintLayers.values.forEach { $0.layer.removeFromSuperlayer() }
        hintLayers = [:]
        CATransaction.commit()
    }

    var isEmpty: Bool { hintLayers.isEmpty }

    func hide(animated: Bool) {
        guard shown else { return }
        shown = false
        generation += 1
        let gen = generation
        let duration = animated ? 0.3 : 0
        if animated {
            for s in surfaces {
                let a = CABasicAnimation(keyPath: "opacity"); a.fromValue = 1; a.toValue = 0; a.duration = duration
                s.root.add(a, forKey: "fade")
                s.root.opacity = 0
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.generation == gen else { return }
            self.clearHints()
            self.setHUD("", on: .zero)
            self.hudText = ""
            self.surfaces.forEach { $0.panel.orderOut(nil); $0.root.removeAllAnimations(); $0.root.opacity = 1 }
        }
    }

    // MARK: drawing

    private static let font: NSFont = {
        let base = NSFont.systemFont(ofSize: 12, weight: .semibold)
        if let d = base.fontDescriptor.withDesign(.rounded) { return NSFont(descriptor: d, size: 12) ?? base }
        return base
    }()

    static func labelSize(_ text: String, icon: Bool) -> CGSize {
        let ts = (text as NSString).size(withAttributes: [.font: font])
        let h: CGFloat = 19
        return CGSize(width: max(h, ceil(ts.width) + 10 + (icon ? 17 : 0)), height: h)
    }

    static func labelImage(_ text: String, icon: NSImage?, tint: NSColor) -> (NSImage, CGSize) {
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: tint]
        let ts = (text as NSString).size(withAttributes: attrs)
        let h: CGFloat = 19
        let iconW: CGFloat = icon == nil ? 0 : 17
        let w = max(h, ceil(ts.width) + 10 + iconW)
        let size = CGSize(width: w, height: h)
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect.insetBy(dx: 0.25, dy: 0.25), xRadius: 5.5, yRadius: 5.5)
            NSColor.white.setFill()
            path.fill()
            NSColor(calibratedWhite: 0, alpha: 0.16).setStroke()
            path.lineWidth = 0.5
            path.stroke()
            var x = (w - ts.width - iconW) / 2
            if let icon {
                icon.draw(in: NSRect(x: 4, y: (h - 15) / 2, width: 15, height: 15))
                x = 4 + iconW
            }
            (text as NSString).draw(at: NSPoint(x: x, y: (h - ts.height) / 2), withAttributes: attrs)
            return true
        }
        return (image, size)
    }

    static func hudImage(_ text: String) -> (NSImage, CGSize) {
        let f = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: NSColor(calibratedWhite: 1, alpha: 0.92)]
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 3
        var a = attrs
        a[.paragraphStyle] = para
        let ts = (text as NSString).boundingRect(with: NSSize(width: 2000, height: 2000), options: [.usesLineFragmentOrigin], attributes: a).size
        let size = CGSize(width: ceil(ts.width) + 22, height: ceil(ts.height) + 12)
        let image = NSImage(size: size, flipped: false) { rect in
            let path = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
            NSColor(calibratedWhite: 0.1, alpha: 0.82).setFill()
            path.fill()
            (text as NSString).draw(with: NSRect(x: 11, y: 6, width: ts.width + 1, height: ts.height), options: [.usesLineFragmentOrigin], attributes: a)
            return true
        }
        return (image, size)
    }

    static func clamp(_ r: CGRect, to s: CGRect) -> CGRect {
        var o = r
        o.origin.x = min(max(o.minX, s.minX), s.maxX - o.width)
        o.origin.y = min(max(o.minY, s.minY), s.maxY - o.height)
        return o
    }
}
