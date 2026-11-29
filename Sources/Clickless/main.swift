import Cocoa

AX.setGlobalTimeout(0.5)   // a frozen app must not stall a scan for the default 6 s

// `Clickless --dump [seconds]`: scan the frontmost app after a delay and print what
// click mode would show (used for testing without the overlay).
if CommandLine.arguments.contains("--dump") {
    let args = CommandLine.arguments
    let delay = args.firstIndex(of: "--dump").flatMap { i in i + 1 < args.count ? Double(args[i + 1]) : nil } ?? 0
    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
    let mode = ClickMode.shared
    if let i = args.firstIndex(of: "--app"), i + 1 < args.count {
        mode.scanner.forcedFront = NSRunningApplication.runningApplications(withBundleIdentifier: args[i + 1]).first
    }
    mode.scanner.skipOcclusion = args.contains("--all")
    mode.scanner.refreshExtrasOwners()
    _ = mode.scanner.scan()            // first pass also wakes up lazy accessibility trees
    let r = mode.scanner.scan()
    var byKind: [String: Int] = [:]
    for t in r.targets { byKind[t.kind.rawValue, default: 0] += 1 }
    print("front: \(r.frontBundle)  menuMode: \(r.menuMode)  targets: \(r.targets.count)  scan: \(r.ms) ms  kinds: \(byKind)")
    print("screen: \(r.screen)  region: \(r.region)  scroll: \(String(describing: r.scrollPoint))")
    let t0 = CFAbsoluteTimeGetCurrent()
    let pages = ClickMode.assign(r, sessionKeys: [:], history: mode.scanner.history)
    print("pages: \(pages.map(\.count))  assign: \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
    for (n, p) in pages.enumerated() {
        print("--- page \(n + 1)")
        for h in p.sorted(by: { $0.key.index < $1.key.index }) {
            let t = h.target
            print(String(format: "%-4@ %-7@ %-22@ p=%.2f (%4.0f,%4.0f %3.0fx%3.0f) %@", h.key.label as NSString,
                         t.kind.rawValue as NSString, "\(t.role)\(t.subrole.isEmpty ? "" : "/" + t.subrole)" as NSString,
                         t.priority, t.frame.minX, t.frame.minY, t.frame.width, t.frame.height,
                         String(t.label.prefix(40)) as NSString))
        }
    }
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
