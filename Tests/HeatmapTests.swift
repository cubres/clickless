import Foundation
import CoreGraphics

private func check(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

@main
private struct HeatmapTests {
    static func main() {
        let started = Date()
        let cacheURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("clickless-heatmap-\(UUID().uuidString).json")
        let dbURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WhatPulse/whatpulse.db")
        let first = ClickHeatmap.load(cacheURL: cacheURL, dbURL: dbURL)
        let buildTime = Date().timeIntervalSince(started)
        print("totalClicks: \(first.totalClicks)")
        print(String(format: "build time: %.3f s", buildTime))
        print("top app bundle ids:")
        for (id, score) in first.appUsage.sorted(by: { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }).prefix(10) {
            print(String(format: "  %@ %.4f", id, score))
        }

        print("density (24x12):")
        for row in 0..<12 {
            var line = ""
            for col in 0..<24 {
                let point = CGPoint(x: (Double(col) + 0.5) / 24, y: (Double(row) + 0.5) / 12)
                let value = first.density(atNormalized: point)
                check(value.isFinite && (0...1).contains(value), "density must stay within 0...1")
                line.append(String(min(9, max(0, Int(value * 10)))) )
            }
            print(line)
        }

        let cacheStart = Date()
        let second = ClickHeatmap.load(cacheURL: cacheURL, dbURL: dbURL)
        let cacheTime = Date().timeIntervalSince(cacheStart)
        check(second.totalClicks == first.totalClicks, "cached click total should match")
        check(second.cells == first.cells, "cached cells should match")
        check(cacheTime < buildTime, "cache load should be faster than initial build")
        let missing = ClickHeatmap.load(cacheURL: cacheURL.appendingPathComponent("missing.json"),
                                        dbURL: URL(fileURLWithPath: "/definitely/missing/whatpulse.db"))
        check(missing.totalClicks == 0, "missing database should return empty heatmap")
        print("PASS: density range, cache equality/faster load, missing database")
        print(String(format: "timings: build %.3f s, cache %.3f s", buildTime, cacheTime))
    }
}
