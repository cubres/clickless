import ApplicationServices
import Cocoa

/// Global keyboard tap: detects Esc Esc and owns the keyboard while click mode is on.
final class KeyTap {
    static let shared = KeyTap()

    private var tap: CFMachPort?
    private var lastEsc: CFAbsoluteTime = 0
    private var swallowUps = Set<Int64>()
    private var swallowMedia = Set<Int>()
    private var heldEsc: DispatchWorkItem?

    private static let escape: Int64 = 53
    private static let space: Int64 = 49
    private static let arrows: Set<Int64> = [123, 124, 125, 126]
    private static let realModifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift]

    var isRunning: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    @discardableResult func start() -> Bool {
        if tap != nil { return true }
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
        var mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        mask |= CGEventMask(1) << 14   // NSEventTypeSystemDefined (media keys)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: { _, type, event, _ in
                                            KeyTap.shared.handle(type, event)
                                        }, userInfo: nil) else { return false }
        tap = t
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, t, 0), .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    /// Health check: re-enable a disabled tap, or rebuild it if that fails.
    func ensureRunning() {
        guard let t = tap else { start(); return }
        if CGEvent.tapIsEnabled(tap: t) { return }
        CGEvent.tapEnable(tap: t, enable: true)
        if !CGEvent.tapIsEnabled(tap: t) {
            CFMachPortInvalidate(t)
            tap = nil
            start()
        }
    }

    private func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        if event.getIntegerValueField(.eventSourceUserData) == Actions.marker { return pass }
        let mode = ClickMode.shared

        if type.rawValue == 14 { return media(event, mode) }
        if type == .flagsChanged {
            if mode.active { mode.modifiersChanged(event.flags) }
            return pass
        }

        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let down = type == .keyDown
        let flags = event.flags
        let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0

        if !down {
            return swallowUps.remove(code) != nil ? nil : pass
        }

        if mode.active { return activeKey(code, flags: flags, repeating: repeating, event: event) }

        // Inactive: watch for Esc Esc.
        guard code == Self.escape, !repeating, flags.intersection(Self.realModifiers).isEmpty,
              Settings.shared.enabled, !isExcludedFrontApp() else {
            lastEsc = 0
            return pass
        }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastEsc <= Settings.shared.doubleEscInterval {
            lastEsc = 0
            heldEsc?.cancel()
            heldEsc = nil
            swallowUps.insert(code)
            DispatchQueue.main.async { mode.enter() }
            return nil
        }
        lastEsc = now
        // With a menu open, the first Esc would close it. Hold it back briefly; if no
        // second Esc follows, send it on.
        if WindowInfo.popupMenuOpen() {
            swallowUps.insert(code)
            let work = DispatchWorkItem { [weak self] in
                self?.heldEsc = nil
                Actions.replayKey(CGKeyCode(Self.escape))
            }
            heldEsc = work
            DispatchQueue.main.asyncAfter(deadline: .now() + Settings.shared.doubleEscInterval + 0.02, execute: work)
            return nil
        }
        return pass
    }

    private func activeKey(_ code: Int64, flags: CGEventFlags, repeating: Bool, event: CGEvent) -> Unmanaged<CGEvent>? {
        let mode = ClickMode.shared
        let mods = flags.intersection(Self.realModifiers)
        if code == Self.escape {
            // With a menu open, Esc closes the menu and click mode stays on; otherwise it ends click mode.
            if mode.showingMenu {
                mode.passthrough(rescanAfter: 0.15)
                return Unmanaged.passUnretained(event)
            }
            swallowUps.insert(code)
            DispatchQueue.main.async { mode.exit(animated: true) }
            return nil
        }
        if let idx = Keyboard.index(forKeyCode: CGKeyCode(code)) {
            ClickMode.log("tap keyDown code=\(code) idx=\(idx) repeat=\(repeating) src=\(event.getIntegerValueField(.eventSourceStateID)) pid=\(event.getIntegerValueField(.eventSourceUnixProcessID))")
            swallowUps.insert(code)
            if !repeating { DispatchQueue.main.async { mode.hintKey(idx, flags: mods) } }
            return nil
        }
        if code == Self.space && mods.isEmpty {
            swallowUps.insert(code)
            if !repeating { DispatchQueue.main.async { mode.nextPage() } }
            return nil
        }
        if Self.arrows.contains(code) && mods.subtracting(.maskShift).isEmpty {
            swallowUps.insert(code)
            DispatchQueue.main.async { mode.scroll(code, flags: mods) }
            return nil
        }
        DispatchQueue.main.async { mode.passthrough() }
        return Unmanaged.passUnretained(event)
    }

    /// Top-row keys in media mode (fallback when the F-key switch is not in effect).
    private func media(_ event: CGEvent, _ mode: ClickMode) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        // While the top row sends real F-keys, media events come from somewhere else
        // (fn + key, brightness or volume software): never treat them as label keys.
        guard mode.active, !FnKeyMode.fKeysActive, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else { return pass }
        let keyType = (ns.data1 & 0xFFFF_0000) >> 16
        let state = (ns.data1 & 0xFF00) >> 8
        ClickMode.log("tap media type=\(keyType) state=\(state) data1=\(ns.data1) pid=\(event.getIntegerValueField(.eventSourceUnixProcessID))")
        guard let idx = Keyboard.index(forMediaKey: keyType) else { return pass }
        if state == 0xA {
            if swallowMedia.insert(keyType).inserted {
                let mods = event.flags.intersection(Self.realModifiers)
                DispatchQueue.main.async { mode.hintKey(idx, flags: mods) }
            }
        } else {
            swallowMedia.remove(keyType)
        }
        return nil
    }

    private func isExcludedFrontApp() -> Bool {
        guard let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier else { return false }
        return Settings.shared.excluded.contains(id)
    }
}
