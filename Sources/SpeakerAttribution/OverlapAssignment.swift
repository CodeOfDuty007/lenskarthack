/// Maximum-weight one-to-one assignment. Zero padding represents unmatched
/// labels. Return only positive edges present in *every* optimal assignment.
struct OverlapAssignment {
    let uniqueColumns: [Int: Int]

    init(_ weights: [[Int]]) {
        let size = max(weights.count, weights.first?.count ?? 0)
        guard let first = weights.first, !first.isEmpty else {
            uniqueColumns = [:]
            return
        }

        // Hungarian algorithm with one-based indices and a sentinel column
        // for the currently unmatched row. Unsigned prices let two Int-sized
        // durations be added without overflow. No total duration is needed.
        var rowPrice = [UInt](repeating: 0, count: size + 1)
        var columnPrice = rowPrice
        var owner = [Int](repeating: 0, count: size + 1)
        for (index, row) in weights.enumerated() {
            rowPrice[index + 1] = UInt(row.max() ?? 0)
        }
        func weight(_ row: Int, _ column: Int) -> UInt {
            guard row <= weights.count, column <= weights[row - 1].count else { return 0 }
            return UInt(weights[row - 1][column - 1])
        }
        func slack(_ row: Int, _ column: Int) -> UInt {
            rowPrice[row] + columnPrice[column] - weight(row, column)
        }

        for root in 1...size {
            owner[0] = root
            var column = 0
            var visited = [Bool](repeating: false, count: size + 1)
            var distance = [UInt](repeating: .max, count: size + 1)
            var previous = [Int](repeating: 0, count: size + 1)
            repeat {
                visited[column] = true
                let row = owner[column]
                var next = 0
                for candidate in 1...size where !visited[candidate] {
                    let cost = slack(row, candidate)
                    if cost < distance[candidate] {
                        distance[candidate] = cost
                        previous[candidate] = column
                    }
                    if distance[candidate] < distance[next] { next = candidate }
                }
                let delta = distance[next]
                for j in 0...size {
                    if visited[j] {
                        rowPrice[owner[j]] -= delta
                        if j != 0 { columnPrice[j] += delta }
                    } else {
                        distance[j] -= delta
                    }
                }
                column = next
            } while owner[column] != 0

            while column != 0 {
                owner[column] = owner[previous[column]]
                column = previous[column]
            }
        }

        // Another optimum can replace a matched edge iff it lies on an
        // alternating cycle of tight edges. Collapse matched pairs to rows
        // and find cycles by transitive closure, including dummy matches.
        var reachable = Array(repeating: Array(repeating: false, count: size + 1), count: size + 1)
        for row in 1...size {
            for column in 1...size where row != owner[column] && slack(row, column) == 0 {
                reachable[row][owner[column]] = true
            }
        }
        for via in 1...size {
            for row in 1...size where reachable[row][via] {
                for target in 1...size where reachable[via][target] {
                    reachable[row][target] = true
                }
            }
        }
        var fixed: [Int: Int] = [:]
        for column in 1...size {
            let row = owner[column]
            if weight(row, column) > 0 && !reachable[row][row] {
                fixed[row - 1] = column - 1
            }
        }
        uniqueColumns = fixed
    }
}
