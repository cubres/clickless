import CoreGraphics

struct AssignCandidate {
    var position: CGPoint
    var priority: Double
    var preferredKey: Int?
}

struct AssignKey {
    var position: CGPoint
}

struct AssignWeights {
    var distance = 1.0
    var priority = 12.0
    var sticky = 4.0
    var base = 20.0
    var maxPages = 6
    var poolFactor = 3
}

enum Assigner {
    /// Assigns each candidate to at most one key and each key at most once per page.
    static func assign(
        _ candidates: [AssignCandidate],
        keys: [AssignKey],
        weights: AssignWeights = AssignWeights()
    ) -> [[Int: Int]] {
        guard !candidates.isEmpty, !keys.isEmpty, weights.maxPages > 0 else { return [] }

        var remaining = Array(candidates.indices)
        var pages: [[Int: Int]] = []
        let poolLimit = max(1, weights.poolFactor) * keys.count

        for _ in 0..<weights.maxPages where !remaining.isEmpty {
            let pool = Array(remaining.sorted {
                if candidates[$0].priority == candidates[$1].priority { return $0 < $1 }
                return candidates[$0].priority > candidates[$1].priority
            }.prefix(poolLimit))

            // Every row gets all real candidates plus one zero-cost dummy per key.
            let columns = pool.count + keys.count
            let assignment = hungarian(rowCount: keys.count, columnCount: columns) { row, column in
                guard column < pool.count else { return 0 }
                let candidateIndex = pool[column]
                let candidate = candidates[candidateIndex]
                let key = keys[row]
                let dx = Double(key.position.x - candidate.position.x)
                let dy = Double(key.position.y - candidate.position.y)
                let distanceSquared = dx * dx + dy * dy
                let stickyBonus = candidate.preferredKey == row ? weights.sticky : 0
                return weights.distance * distanceSquared
                    - weights.priority * candidate.priority
                    - stickyBonus
                    - weights.base
            }

            var page: [Int: Int] = [:]
            for (keyIndex, column) in assignment.enumerated() where column >= 0 && column < pool.count {
                page[pool[column]] = keyIndex
            }

            if page.isEmpty, !remaining.isEmpty {
                // Ensure even unusually distant candidates make progress.
                let candidateIndex = remaining.max {
                    if candidates[$0].priority == candidates[$1].priority { return $0 > $1 }
                    return candidates[$0].priority < candidates[$1].priority
                }!
                let nearestKey = keys.indices.min { lhs, rhs in
                    let a = candidates[candidateIndex].position
                    let ldx = Double(keys[lhs].position.x - a.x)
                    let ldy = Double(keys[lhs].position.y - a.y)
                    let rdx = Double(keys[rhs].position.x - a.x)
                    let rdy = Double(keys[rhs].position.y - a.y)
                    return ldx * ldx + ldy * ldy < rdx * rdx + rdy * rdy
                }!
                page[candidateIndex] = nearestKey
            }

            let placed = Set(page.keys)
            remaining.removeAll { placed.contains($0) }
            pages.append(page)
        }
        return pages
    }

    /// Classic rectangular Hungarian algorithm for rows <= columns.
    private static func hungarian(
        rowCount: Int,
        columnCount: Int,
        cost: (Int, Int) -> Double
    ) -> [Int] {
        guard rowCount > 0 else { return [] }
        precondition(rowCount <= columnCount)

        var rowPotential = Array(repeating: 0.0, count: rowCount + 1)
        var columnPotential = Array(repeating: 0.0, count: columnCount + 1)
        var matchedRow = Array(repeating: 0, count: columnCount + 1)
        var previousColumn = Array(repeating: 0, count: columnCount + 1)

        for row in 1...rowCount {
            matchedRow[0] = row
            var currentColumn = 0
            var minimumSlack = Array(repeating: Double.infinity, count: columnCount + 1)
            var used = Array(repeating: false, count: columnCount + 1)

            repeat {
                used[currentColumn] = true
                let currentRow = matchedRow[currentColumn]
                var delta = Double.infinity
                var nextColumn = 0

                for column in 1...columnCount where !used[column] {
                    let reduced = cost(currentRow - 1, column - 1)
                        - rowPotential[currentRow] - columnPotential[column]
                    if reduced < minimumSlack[column] {
                        minimumSlack[column] = reduced
                        previousColumn[column] = currentColumn
                    }
                    if minimumSlack[column] < delta {
                        delta = minimumSlack[column]
                        nextColumn = column
                    }
                }

                for column in 0...columnCount {
                    if used[column] {
                        rowPotential[matchedRow[column]] += delta
                        columnPotential[column] -= delta
                    } else {
                        minimumSlack[column] -= delta
                    }
                }
                currentColumn = nextColumn
            } while matchedRow[currentColumn] != 0

            repeat {
                let prior = previousColumn[currentColumn]
                matchedRow[currentColumn] = matchedRow[prior]
                currentColumn = prior
            } while currentColumn != 0
        }

        var result = Array(repeating: -1, count: rowCount)
        for column in 1...columnCount where matchedRow[column] != 0 {
            result[matchedRow[column] - 1] = column - 1
        }
        return result
    }
}
