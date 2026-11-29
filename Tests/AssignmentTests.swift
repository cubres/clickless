import CoreGraphics
import Foundation

var checks = 0
var failures = 0

func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    checks += 1
    if !condition() {
        failures += 1
        print("FAIL: \(message)")
    }
}

func key(_ x: CGFloat, _ y: CGFloat = 0) -> AssignKey {
    AssignKey(position: CGPoint(x: x, y: y))
}

func candidate(_ x: CGFloat, _ y: CGFloat = 0, priority: Double = 0.5, preferred: Int? = nil) -> AssignCandidate {
    AssignCandidate(position: CGPoint(x: x, y: y), priority: priority, preferredKey: preferred)
}

@main
struct AssignmentTests {
    static func main() {
        // 1. Exact positions on a 3 by 3 key grid.
        let gridKeys = (0..<3).flatMap { y in (0..<3).map { x in key(CGFloat(x), CGFloat(y)) } }
        let gridCandidates = (0..<3).flatMap { y in (0..<3).map { x in candidate(CGFloat(x), CGFloat(y)) } }
        let gridPage = Assigner.assign(gridCandidates, keys: gridKeys).first ?? [:]
        check(gridPage.count == 9, "all nine exact-position candidates are assigned")
        for index in gridCandidates.indices {
            check(gridPage[index] == index, "grid candidate \(index) gets its matching key")
        }

// 2. Importance wins a contested nearby key.
        let contested = Assigner.assign(
            [candidate(0, priority: 0.9), candidate(0, priority: 0.1)],
            keys: [key(0), key(1)]
        )
        check(contested.first?[0] == 0, "higher-priority candidate gets the exact key")
        check(contested.first?[1] == 1, "lower-priority candidate gets the remaining key")

// 3. Pages contain no repeated candidates or keys, and the first page fills the keyboard.
        let rowCounts = [12, 13, 13, 11, 10]
        let keys = rowCounts.enumerated().flatMap { row, count in
            (0..<count).map { i in
                let x = 0.5 + 14.0 * Double(i) / Double(count - 1)
                return key(CGFloat(x), CGFloat(row))
            }
        }
        let randomCandidates = (0..<200).map { _ in
            candidate(CGFloat.random(in: 0...15), CGFloat.random(in: 0...5), priority: Double.random(in: 0...1))
        }
        let pages = Assigner.assign(randomCandidates, keys: keys)
        var seenCandidates = Set<Int>()
        var allUnique = true
        for page in pages {
            if Set(page.values).count != page.count { allUnique = false }
            for candidateIndex in page.keys {
                if !seenCandidates.insert(candidateIndex).inserted { allUnique = false }
            }
        }
        check(keys.count == 59, "grid has 59 keys")
        check(allUnique, "candidates appear at most once and keys do not repeat per page")
        check(pages.first?.count == 59, "first page uses all 59 keys")

        // 4. Sticky preference breaks an equal-distance tie.
        let sticky = Assigner.assign([candidate(0, preferred: 1)], keys: [key(-1), key(1)])
        check(sticky.first?[0] == 1, "preferred equidistant key is selected")

        // 5. Full assignment performance.
        let performanceCandidates = (0..<400).map { _ in
            candidate(CGFloat.random(in: 0...15), CGFloat.random(in: 0...5), priority: Double.random(in: 0...1))
        }
        let start = ProcessInfo.processInfo.systemUptime
        let performancePages = Assigner.assign(performanceCandidates, keys: keys)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        check(elapsed < 0.060, "400 by 59 assignment completes under 60 ms (\(elapsed * 1_000) ms)")
        check(!performancePages.isEmpty, "performance assignment returns a page")

        print("\(checks - failures)/\(checks) checks passed; assignment timing: \(String(format: "%.3f", elapsed * 1_000)) ms")
        if failures > 0 { exit(1) }
    }
}
