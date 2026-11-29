import Carbon
import CoreGraphics
import Foundation

/// One physical key that can carry a hint.
struct HintKey {
    let index: Int
    let keyCode: CGKeyCode
    let label: String
    /// Key centre in key units: x 0...15 left to right, y 0 (function row) ... 4 (Z row).
    let position: CGPoint
    let row: Int
}

/// Physical ANSI keyboard model. Key codes are positional, so this works with any
/// input source; labels come from the ASCII-capable layout (QWERTY for "ABC").
enum Keyboard {
    /// (row, [(virtual key code, x centre)]), matching a MacBook keyboard.
    private static let layout: [(Int, [(CGKeyCode, Double, String)])] = [
        (0, [(122, 2, "F1"), (120, 3, "F2"), (99, 4, "F3"), (118, 5, "F4"), (96, 6, "F5"), (97, 7, "F6"),
             (98, 8, "F7"), (100, 9, "F8"), (101, 10, "F9"), (109, 11, "F10"), (103, 12, "F11"), (111, 13, "F12")]),
        (1, [(50, 0.5, "`"), (18, 1.5, "1"), (19, 2.5, "2"), (20, 3.5, "3"), (21, 4.5, "4"), (23, 5.5, "5"),
             (22, 6.5, "6"), (26, 7.5, "7"), (28, 8.5, "8"), (25, 9.5, "9"), (29, 10.5, "0"), (27, 11.5, "-"), (24, 12.5, "=")]),
        (2, [(12, 2, "Q"), (13, 3, "W"), (14, 4, "E"), (15, 5, "R"), (17, 6, "T"), (16, 7, "Y"), (32, 8, "U"),
             (34, 9, "I"), (31, 10, "O"), (35, 11, "P"), (33, 12, "["), (30, 13, "]"), (42, 14.25, "\\")]),
        (3, [(0, 2.25, "A"), (1, 3.25, "S"), (2, 4.25, "D"), (3, 5.25, "F"), (5, 6.25, "G"), (4, 7.25, "H"),
             (38, 8.25, "J"), (40, 9.25, "K"), (37, 10.25, "L"), (41, 11.25, ";"), (39, 12.25, "'")]),
        (4, [(6, 2.75, "Z"), (7, 3.75, "X"), (8, 4.75, "C"), (9, 5.75, "V"), (11, 6.75, "B"), (45, 7.75, "N"),
             (46, 8.75, "M"), (43, 9.75, ","), (47, 10.75, "."), (44, 11.75, "/")]),
    ]

    static let keys: [HintKey] = {
        var out: [HintKey] = []
        for (row, codes) in layout {
            for (code, x, fallback) in codes {
                let label = row == 0 ? fallback : (character(for: code)?.uppercased() ?? fallback)
                out.append(HintKey(index: out.count, keyCode: code, label: label.isEmpty ? fallback : label,
                                   position: CGPoint(x: x, y: Double(row)), row: row))
            }
        }
        return out
    }()

    private static let byCode: [CGKeyCode: Int] = {
        var m: [CGKeyCode: Int] = [:]
        for k in keys { m[k.keyCode] = k.index }
        // Top-row keys in "media" mode on Apple keyboards send these codes instead of F3...F6.
        let f = { (n: Int) in keys.first { $0.label == "F\(n)" }!.index }
        m[160] = f(3)   // Mission Control
        m[131] = f(4)   // Launchpad (older keyboards)
        m[177] = f(4)   // Spotlight
        m[176] = f(5)   // Dictation
        m[178] = f(6)   // Do Not Disturb
        return m
    }()

    /// NX_KEYTYPE_* (system-defined media events) to F-key index, used if the
    /// function-key mode switch is unavailable.
    private static let byMedia: [Int: Int] = {
        let f = { (n: Int) in keys.first { $0.label == "F\(n)" }!.index }
        return [3: f(1), 2: f(2), 22: f(5), 21: f(6), 18: f(7), 20: f(7), 16: f(8),
                17: f(9), 19: f(9), 7: f(10), 1: f(11), 0: f(12)]
    }()

    static func index(forKeyCode code: CGKeyCode) -> Int? { byCode[code] }
    static func index(forMediaKey type: Int) -> Int? { byMedia[type] }

    /// Character printed by `keyCode` in the current ASCII-capable layout.
    static func character(for keyCode: CGKeyCode) -> String? {
        guard let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        return data.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var dead: UInt32 = 0
            var length = 0
            var chars = [UniChar](repeating: 0, count: 4)
            let err = UCKeyTranslate(base, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0,
                                     UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit),
                                     &dead, 4, &length, &chars)
            guard err == noErr, length > 0 else { return nil }
            return String(utf16CodeUnits: chars, count: length)
        }
    }
}

/// Switches the top row to real F1...F12 while click mode is on, and back afterwards.
enum FnKeyMode {
    private static var connect: io_connect_t = {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(kIOHIDSystemClass))
        var c: io_connect_t = 0
        if service != 0 { IOServiceOpen(service, mach_task_self_, UInt32(kIOHIDParamConnectType), &c) }
        IOObjectRelease(service)
        return c
    }()
    private static let pendingKey = "fnModeRestorePending"
    private static var switched = false

    static func get() -> UInt32? {
        guard connect != 0 else { return nil }
        var v: UInt32 = 0
        var size: IOByteCount = 0
        let r = IOHIDGetParameter(connect, kIOHIDFKeyModeKey as CFString, IOByteCount(MemoryLayout<UInt32>.size), &v, &size)
        return r == KERN_SUCCESS ? v : nil
    }

    @discardableResult static func set(_ value: UInt32) -> Bool {
        guard connect != 0 else { return false }
        var v = value
        return IOHIDSetParameter(connect, kIOHIDFKeyModeKey as CFString, &v, IOByteCount(MemoryLayout<UInt32>.size)) == KERN_SUCCESS
    }

    /// Top row becomes F1...F12 (only if it was in media mode). The restore marker is
    /// written first, so a crash at any point is repaired on the next launch.
    /// True while the top row sends real F1...F12 (switched by us, or already set by you).
    static private(set) var fKeysActive = false

    static func useStandardKeys() {
        let mode = get()
        fKeysActive = mode == 1
        guard !switched, mode == 0 else { return }
        UserDefaults.standard.set(true, forKey: pendingKey)
        UserDefaults.standard.synchronize()
        if set(1) {
            switched = true
            fKeysActive = true
        } else {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
    }

    static func restore() {
        guard switched else { return }
        fKeysActive = false
        if set(0) || set(0) {
            switched = false
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
    }

    /// From a crash signal handler: no allocation-heavy work, just put the keys back.
    static func emergencyRestore() {
        if switched { _ = set(0) }
    }

    /// After a crash during click mode, put the media keys back.
    static func recoverAfterCrash() {
        if UserDefaults.standard.bool(forKey: pendingKey), set(0) {
            UserDefaults.standard.removeObject(forKey: pendingKey)
        }
    }
}
