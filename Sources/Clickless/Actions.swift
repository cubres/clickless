import ApplicationServices
import Cocoa

/// Synthesised mouse and scroll input. Events carry a marker so our own key tap ignores them.
enum Actions {
    static let marker: Int64 = 0x434C_4B4C   // "CLKL"
    private static let queue = DispatchQueue(label: "clickless.actions", qos: .userInteractive)
    private static let source = CGEventSource(stateID: .hidSystemState)

    /// Only ⌘ ⇧ ⌥ are passed on to clicks; ⌃ selects right-click instead.
    static func clickFlags(_ f: CGEventFlags) -> CGEventFlags {
        f.intersection([.maskCommand, .maskShift, .maskAlternate])
    }

    static func click(at p: CGPoint, right: Bool = false, flags: CGEventFlags = [], clickState: Int = 1,
                      completion: (() -> Void)? = nil) {
        queue.async {
            post(mouse: .mouseMoved, at: p, flags: flags, state: 0)
            usleep(12_000)
            post(mouse: right ? .rightMouseDown : .leftMouseDown, at: p, flags: flags, state: clickState)
            usleep(9_000)
            post(mouse: right ? .rightMouseUp : .leftMouseUp, at: p, flags: flags, state: clickState)
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }

    static func hover(_ p: CGPoint) {
        queue.async { post(mouse: .mouseMoved, at: p, flags: [], state: 0) }
    }

    private static func post(mouse type: CGEventType, at p: CGPoint, flags: CGEventFlags, state: Int) {
        let button: CGMouseButton = (type == .rightMouseDown || type == .rightMouseUp) ? .right : .left
        guard let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.flags = flags
        if state > 0 { e.setIntegerValueField(.mouseEventClickState, value: Int64(state)) }
        e.setIntegerValueField(.eventSourceUserData, value: marker)
        e.post(tap: .cghidEventTap)
    }

    /// AXPress / AXShowMenu off the main thread (menu-opening presses can block the caller).
    static func perform(_ e: AXUIElement, _ action: String, fallback: (() -> Void)? = nil) {
        queue.async {
            AXUIElementSetMessagingTimeout(e, 0.6)
            let r = AXUIElementPerformAction(e, action as CFString)
            ClickMode.log("perform \(action) -> \(r.rawValue)")
            if r != .success && r != .cannotComplete, let fallback { DispatchQueue.main.async(execute: fallback) }
        }
    }

    /// Smooth scroll: a short burst of pixel deltas under the given point.
    static func scroll(dx: Int, dy: Int, at p: CGPoint?) {
        queue.async {
            if let p {
                let cur = CGEvent(source: nil)?.location ?? p
                if hypot(cur.x - p.x, cur.y - p.y) > 1 { CGWarpMouseCursorPosition(p); CGAssociateMouseAndMouseCursorPosition(1) }
            }
            let steps = 6
            for n in 0..<steps {
                let ddx = dx / steps + (n == 0 ? dx % steps : 0)
                let ddy = dy / steps + (n == 0 ? dy % steps : 0)
                if let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                                   wheel1: Int32(ddy), wheel2: Int32(ddx), wheel3: 0) {
                    e.setIntegerValueField(.eventSourceUserData, value: marker)
                    e.post(tap: .cghidEventTap)
                }
                usleep(11_000)
            }
        }
    }

    /// Re-sends a key we held back (an Esc that was not part of a double press).
    static func replayKey(_ code: CGKeyCode) {
        for down in [true, false] {
            if let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) {
                e.setIntegerValueField(.eventSourceUserData, value: marker)
                e.post(tap: .cghidEventTap)
            }
        }
    }
}
