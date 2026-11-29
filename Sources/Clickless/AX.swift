import ApplicationServices
import Cocoa

/// Thin helpers over the Accessibility C API. All coordinates are AX/CG global
/// coordinates: origin at the top-left of the primary display, y grows down.
enum AX {
    struct Info {
        var role = ""
        var subrole = ""
        var title = ""
        var desc = ""
        var frame = CGRect.null
        var enabled = true
        var children: [AXUIElement] = []
        var label: String { !title.isEmpty ? title : desc }
    }

    private static let batch: [String] = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXChildrenAttribute,
    ]

    /// One IPC round trip for the attributes the scanner needs.
    static func info(_ e: AXUIElement, children: Bool = true) -> Info? {
        var values: CFArray?
        let names = (children ? batch : Array(batch.dropLast())) as CFArray
        guard AXUIElementCopyMultipleAttributeValues(e, names, AXCopyMultipleAttributeOptions(rawValue: 0), &values) == .success,
              let arr = values as [AnyObject]?, arr.count >= 7 else { return nil }
        var i = Info()
        i.role = arr[0] as? String ?? ""
        i.subrole = arr[1] as? String ?? ""
        var p = CGPoint.zero, s = CGSize.zero
        let hasP = point(arr[2], &p), hasS = size(arr[3], &s)
        if hasP && hasS { i.frame = CGRect(origin: p, size: s) }
        if let b = arr[4] as? Bool { i.enabled = b }
        i.title = arr[5] as? String ?? ""
        i.desc = arr[6] as? String ?? ""
        if children, arr.count > 7, let kids = arr[7] as? [AXUIElement] { i.children = kids }
        return i
    }

    private static func point(_ v: AnyObject, _ out: inout CGPoint) -> Bool {
        guard CFGetTypeID(v) == AXValueGetTypeID() else { return false }
        let ax = v as! AXValue
        return AXValueGetType(ax) == .cgPoint && AXValueGetValue(ax, .cgPoint, &out)
    }

    private static func size(_ v: AnyObject, _ out: inout CGSize) -> Bool {
        guard CFGetTypeID(v) == AXValueGetTypeID() else { return false }
        let ax = v as! AXValue
        return AXValueGetType(ax) == .cgSize && AXValueGetValue(ax, .cgSize, &out)
    }

    static func attr<T>(_ e: AXUIElement, _ name: String) -> T? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v as? T
    }

    static func element(_ e: AXUIElement, _ name: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func frame(_ e: AXUIElement) -> CGRect {
        info(e, children: false)?.frame ?? .null
    }

    @discardableResult static func set(_ e: AXUIElement, _ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(e, name as CFString, value) == .success
    }

    static func actions(_ e: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(e, &names) == .success else { return [] }
        return (names as? [String]) ?? []
    }

    @discardableResult static func perform(_ e: AXUIElement, _ action: String) -> Bool {
        AXUIElementPerformAction(e, action as CFString) == .success
    }

    static func pid(_ e: AXUIElement) -> pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(e, &p)
        return p
    }

    static func hitTest(_ app: AXUIElement, _ p: CGPoint) -> AXUIElement? {
        var e: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(p.x), Float(p.y), &e) == .success else { return nil }
        return e
    }

    /// Global default for every element (children do not inherit an app's own timeout).
    static func setGlobalTimeout(_ seconds: Float) {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), seconds)
    }

    static func app(_ pid: pid_t, timeout: Float = 0.3) -> AXUIElement {
        let a = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(a, timeout)
        return a
    }

    /// Web search via the parameterized attribute WebKit, Chromium and Firefox support.
    static func search(_ root: AXUIElement, keys: [String], limit: Int) -> [AXUIElement] {
        let q: [String: Any] = [
            "AXSearchKey": keys, "AXResultsLimit": limit, "AXDirection": "AXDirectionNext",
            "AXImmediateDescendantsOnly": false, "AXVisibleOnly": true,
        ]
        var res: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(root, "AXUIElementsForSearchPredicate" as CFString,
                                                         q as CFDictionary, &res) == .success else { return [] }
        return (res as? [AXUIElement]) ?? []
    }
}

/// On-screen windows from the window server, front to back.
struct WindowInfo {
    let pid: pid_t
    let bounds: CGRect
    let layer: Int
    let alpha: Double

    static let popupMenuLayer = 101

    static func onScreen() -> [WindowInfo] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let me = getpid()
        return list.compactMap { d in
            guard let pid = d[kCGWindowOwnerPID as String] as? pid_t, pid != me,
                  let b = d[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: b as CFDictionary) else { return nil }
            let layer = d[kCGWindowLayer as String] as? Int ?? 0
            let alpha = d[kCGWindowAlpha as String] as? Double ?? 1
            return WindowInfo(pid: pid, bounds: rect, layer: layer, alpha: alpha)
        }
    }

    /// Open menus (and menu-like popups) are windows at the pop-up menu level.
    static func popups(_ all: [WindowInfo]) -> [WindowInfo] {
        all.filter { $0.layer == popupMenuLayer && $0.alpha > 0.05 && $0.bounds.width > 20 && $0.bounds.height > 14 }
    }

    static func popupMenuOpen() -> Bool { !popups(onScreen()).isEmpty }
}

enum ScreenGeometry {
    /// Height of the primary display, used to flip between AX and Cocoa coordinates.
    static var primaryHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Screen frame in AX (top-left origin) coordinates.
    static func axFrame(of screen: NSScreen) -> CGRect {
        let f = screen.frame
        return CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
    }

    static func screen(containing p: CGPoint) -> NSScreen? {
        NSScreen.screens.first { axFrame(of: $0).contains(p) }
    }

    static func screen(for rect: CGRect) -> NSScreen {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        if let s = screen(containing: c) { return s }
        return NSScreen.screens.max { axFrame(of: $0).intersection(rect).area < axFrame(of: $1).intersection(rect).area }
            ?? NSScreen.main ?? NSScreen.screens[0]
    }
}

extension CGRect {
    var area: CGFloat { isNull || isEmpty ? 0 : width * height }
    var center: CGPoint { CGPoint(x: midX, y: midY) }
}
