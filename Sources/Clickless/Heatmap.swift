import Foundation
import CoreGraphics
import SQLite3

final class ClickHeatmap: Codable {
    let cols: Int
    let rows: Int
    let cells: [Double]
    let totalClicks: Int
    let appUsage: [String: Double]

    private struct Cache: Codable {
        let cols: Int
        let rows: Int
        let cells: [Double]
        let totalClicks: Int
        let appUsage: [String: Double]
    }

    static let empty = ClickHeatmap(
        cols: 64, rows: 40, cells: Array(repeating: 0.5, count: 64 * 40),
        totalClicks: 0, appUsage: [:]
    )

    private init(cols: Int, rows: Int, cells: [Double], totalClicks: Int, appUsage: [String: Double]) {
        self.cols = cols
        self.rows = rows
        self.cells = cells
        self.totalClicks = totalClicks
        self.appUsage = appUsage
    }

    static func load(cacheURL: URL, dbURL: URL, maxAge: TimeInterval = 86_400) -> ClickHeatmap {
        if let values = try? Data(contentsOf: cacheURL),
           Date().timeIntervalSince((try? cacheURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) < maxAge,
           let cached = try? JSONDecoder().decode(Cache.self, from: values),
           cached.cols == 64, cached.rows == 40, cached.cells.count == 64 * 40,
           cached.cells.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1 }) {
            return ClickHeatmap(cols: cached.cols, rows: cached.rows, cells: cached.cells,
                                totalClicks: max(0, cached.totalClicks), appUsage: cached.appUsage)
        }

        guard let rebuilt = build(dbURL: dbURL) else { return .empty }
        let cache = Cache(cols: rebuilt.cols, rows: rebuilt.rows, cells: rebuilt.cells,
                          totalClicks: rebuilt.totalClicks, appUsage: rebuilt.appUsage)
        if let data = try? JSONEncoder().encode(cache) {
            try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: cacheURL, options: .atomic)
        }
        return rebuilt
    }

    func density(atNormalized p: CGPoint) -> Double {
        guard cells.count == cols * rows, cols > 0, rows > 0 else { return 0.5 }
        let gx = min(Double(cols - 1), max(0, Double(p.x.isFinite ? p.x : 0) * Double(cols) - 0.5))
        let gy = min(Double(rows - 1), max(0, Double(p.y.isFinite ? p.y : 0) * Double(rows) - 0.5))
        let x0 = Int(gx), y0 = Int(gy)
        let x1 = min(cols - 1, x0 + 1), y1 = min(rows - 1, y0 + 1)
        let fx = gx - Double(x0), fy = gy - Double(y0)
        let top = cells[y0 * cols + x0] * (1 - fx) + cells[y0 * cols + x1] * fx
        let bottom = cells[y1 * cols + x0] * (1 - fx) + cells[y1 * cols + x1] * fx
        return min(1, max(0, top * (1 - fy) + bottom * fy))
    }

    private static func build(dbURL: URL) -> ClickHeatmap? {
        guard FileManager.default.fileExists(atPath: dbURL.path) else { return nil }
        var db: OpaquePointer?
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789/-._~")
        let encodedPath = dbURL.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? dbURL.path
        let uri = "file:\(encodedPath)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let connection = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(connection) }

        let cols = 64, rows = 40
        var histogram = Array(repeating: 0.0, count: cols * rows)
        var clicks = 0
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection,
            "SELECT x, y FROM mousepoints WHERE x BETWEEN 0 AND 1 AND y BETWEEN 0 AND 1",
            -1, &statement, nil) == SQLITE_OK, let query = statement else { return nil }
        defer { sqlite3_finalize(query) }
        while sqlite3_step(query) == SQLITE_ROW {
            let x = sqlite3_column_double(query, 0), y = sqlite3_column_double(query, 1)
            guard x.isFinite, y.isFinite, x >= 0, x <= 1, y >= 0, y <= 1 else { continue }
            let ix = min(cols - 1, Int(x * Double(cols)))
            let iy = min(rows - 1, Int(y * Double(rows)))
            histogram[iy * cols + ix] += 1
            clicks += 1
        }

        let apps = readAppUsage(connection)
        let blurred = blur(histogram, cols: cols, rows: rows, sigma: 1.3)
        let peak = blurred.max() ?? 0
        let normalized = peak > 0 ? blurred.map { $0 / peak } : Array(repeating: 0.5, count: cols * rows)
        return ClickHeatmap(cols: cols, rows: rows, cells: normalized, totalClicks: clicks, appUsage: apps)
    }

    private static func readAppUsage(_ db: OpaquePointer) -> [String: Double] {
        let sql = """
        SELECT a.bundle_identifier, i.path, SUM(COALESCE(i.clicks, 0) + COALESCE(i.keys, 0) / 10.0)
        FROM input_per_application AS i
        LEFT JOIN applications AS a ON a.path = i.path
        GROUP BY a.bundle_identifier, i.path
        """
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let query = statement else { return [:] }
        defer { sqlite3_finalize(query) }
        var scores: [String: Double] = [:]
        while sqlite3_step(query) == SQLITE_ROW {
            let bundle = sqlite3_column_text(query, 0).map { String(cString: $0) }
            let path = sqlite3_column_text(query, 1).map { String(cString: $0) } ?? ""
            let key: String
            if let bundle, !bundle.isEmpty {
                key = bundle
            } else if let range = path.range(of: ".app/") {
                key = String(path[..<range.lowerBound]) + ".app"
            } else {
                continue
            }
            let score = sqlite3_column_double(query, 2)
            if score.isFinite, score > 0 { scores[key, default: 0] += score }
        }
        guard let peak = scores.values.max(), peak > 0 else { return [:] }
        return scores.mapValues { min(1, max(0, $0 / peak)) }
    }

    private static func blur(_ input: [Double], cols: Int, rows: Int, sigma: Double) -> [Double] {
        let radius = Int(ceil(3 * sigma))
        let weights = (-radius...radius).map { offset in
            exp(-Double(offset * offset) / (2 * sigma * sigma))
        }
        let total = weights.reduce(0, +)
        let kernel = weights.map { $0 / total }
        var horizontal = Array(repeating: 0.0, count: input.count)
        var output = Array(repeating: 0.0, count: input.count)
        for y in 0..<rows {
            for x in 0..<cols {
                for offset in -radius...radius {
                    let sx = min(cols - 1, max(0, x + offset))
                    horizontal[y * cols + x] += input[y * cols + sx] * kernel[offset + radius]
                }
            }
        }
        for y in 0..<rows {
            for x in 0..<cols {
                for offset in -radius...radius {
                    let sy = min(rows - 1, max(0, y + offset))
                    output[y * cols + x] += horizontal[sy * cols + x] * kernel[offset + radius]
                }
            }
        }
        return output
    }
}
