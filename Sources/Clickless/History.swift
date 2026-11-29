import Foundation

/// What you click in click mode, per element signature. Used to rank targets and to
/// give an element the same key every time (muscle memory).
final class History {
    private struct Entry: Codable {
        var count: Double
        var key: Int?
        var last: Date
    }

    private let url: URL
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var saveScheduled = false

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            let cutoff = Date().addingTimeInterval(-120 * 86400)
            entries = decoded.filter { $0.value.last > cutoff }
        }
    }

    /// 0...1, grows with how often this element was clicked.
    func boost(_ sig: String) -> Double {
        lock.lock(); defer { lock.unlock() }
        guard let e = entries[sig] else { return 0 }
        return min(1, log2(1 + e.count) / 4)
    }

    func preferredKey(_ sig: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return entries[sig]?.key
    }

    func record(_ sig: String, key: Int) {
        lock.lock()
        var e = entries[sig] ?? Entry(count: 0, key: nil, last: Date())
        e.count += 1
        e.key = key
        e.last = Date()
        entries[sig] = e
        let schedule = !saveScheduled
        saveScheduled = true
        lock.unlock()
        if schedule {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { self.save() }
        }
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    func reset() {
        lock.lock(); entries = [:]; lock.unlock()
        save()
    }

    func save() {
        lock.lock()
        saveScheduled = false
        let snapshot = entries
        lock.unlock()
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(snapshot) { try? data.write(to: url, options: .atomic) }
    }
}

/// User preferences (UserDefaults).
final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    static let supportDir: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Clickless", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Games and exam apps, where Esc Esc must stay untouched.
    static let defaultExcluded: Set<String> = ["com.nvidia.gfnpc.mall", "org.collegeboard.bluebook"]

    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }
    /// Max gap between the two Esc presses.
    var doubleEscInterval: Double {
        get { d.object(forKey: "doubleEscInterval") as? Double ?? 0.35 }
        set { d.set(newValue, forKey: "doubleEscInterval") }
    }
    /// Click mode fades out after this many seconds without a key press.
    var idleTimeout: Double {
        get { d.object(forKey: "idleTimeout") as? Double ?? 3.0 }
        set { d.set(newValue, forKey: "idleTimeout") }
    }
    var includeOtherWindows: Bool {
        get { d.object(forKey: "includeOtherWindows") as? Bool ?? true }
        set { d.set(newValue, forKey: "includeOtherWindows") }
    }
    var excluded: Set<String> {
        get { Set(d.stringArray(forKey: "excluded") ?? Array(Self.defaultExcluded)) }
        set { d.set(Array(newValue).sorted(), forKey: "excluded") }
    }
    /// Number of times click mode was opened; the key legend is shown for the first ones.
    var activations: Int {
        get { d.integer(forKey: "activations") }
        set { d.set(newValue, forKey: "activations") }
    }
}
