struct WordEdit {
    let source: Range<Int>
    let target: Range<Int>
}

struct AmountSpan {
    let start: Int
    let value: String
    let symbol: String?
}

/// Only the scoring worksheet permits one amount (factor, scale, currency)
/// to consume up to three words on either side. Those optional jumps can
/// change length at zero cost, so keep that separate scoring recurrence.
func wordEdits(_ source: [String], _ target: [String],
               sourceAmounts: [Int: [AmountSpan]] = [:], targetAmounts: [Int: [AmountSpan]] = [:],
               sameInterval: ((Int, Int) -> Bool)? = nil) -> [WordEdit] {
    guard !sourceAmounts.isEmpty, !targetAmounts.isEmpty else {
        return wordEdits(source, target, checkCancellation: {}, sameInterval: sameInterval)
    }
    enum Step: UInt8 { case same, replace, remove, insert, amount, unitChange }
    var jumps: [Int: (Int, Int)] = [:]
    let width = target.count + 1
    var path = Array(repeating: Step.same, count: (source.count + 1) * width)
    // One edit must always outweigh every possible timing tie-break combined.
    let unit = sameInterval == nil ? 1 : min(source.count, target.count) + 1
    var previous = (0...target.count).map { $0 * unit }
    var older = previous
    var oldest = previous
    var row = previous
    for j in target.indices { path[j + 1] = .insert }
    for i in 1..<(source.count + 1) {
        row[0] = i * unit
        path[i * width] = .remove
        let amounts = sourceAmounts[i]
        for j in 1..<width {
            let same = source[i - 1] == target[j - 1]
            var cost = previous[j - 1] + (same ? 0 : unit)
            if same, sameInterval?(i - 1, j - 1) == true { cost -= 1 }
            var step: Step = same ? .same : .replace
            if previous[j] + unit < cost {
                cost = previous[j] + unit
                step = .remove
            }
            if row[j - 1] + unit < cost {
                cost = row[j - 1] + unit
                step = .insert
            }
            if let amounts, let candidates = targetAmounts[j] {
                for a in amounts {
                    let prior = a.start == i - 1 ? previous : a.start == i - 2 ? older : oldest
                    for b in candidates where a.value == b.value {
                        let sameUnit = a.symbol == b.symbol
                        let jump = prior[b.start] + (sameUnit ? 0 : unit)
                        if jump < cost {
                            cost = jump
                            step = sameUnit ? .amount : .unitChange
                            jumps[i * width + j] = (a.start, b.start)
                        }
                    }
                }
            }
            row[j] = cost
            path[i * width + j] = step
        }
        swap(&oldest, &older)
        swap(&older, &previous)
        swap(&previous, &row)
    }
    var i = source.count, j = target.count
    var edits: [WordEdit] = []
    while i > 0 || j > 0 {
        let step = path[i * width + j]
        let endI = i, endJ = j
        switch step {
        case .same, .replace:
            i -= 1
            j -= 1
        case .remove: i -= 1
        case .insert: j -= 1
        case .amount, .unitChange:
            (i, j) = jumps[i * width + j]!
        }
        if step == .unitChange || step == .replace || step == .remove || step == .insert {
            edits.append(WordEdit(source: i..<endI, target: j..<endJ))
        }
    }
    return edits.reversed()
}

/// Align the complete live and final readings. Prefer the diagonal on ties,
/// then a removal, after favoring matches supported by source timing.
func wordEdits(_ source: [String], _ target: [String],
               checkCancellation: () throws -> Void,
               sameInterval: ((Int, Int) -> Bool)?) rethrows -> [WordEdit] {
    try checkCancellation()
    guard source != target else { return [] }
    // Preserve Swift String equality, including canonical Unicode equivalence,
    // with one dictionary lookup per input key instead of per alignment cell.
    var ids: [String: Int] = [:]
    func id(_ word: String) -> Int {
        if let known = ids[word] { return known }
        let next = ids.count
        ids[word] = next
        return next
    }
    let alignment = WordAlignment(source: source.map(id), target: target.map(id),
                                 unit: sameInterval == nil ? 1 : min(source.count, target.count) + 1,
                                 sameInterval: sameInterval)
    var edits: [WordEdit] = []
    try alignment.trace(source.indices, target.indices, budget: max(32, abs(source.count - target.count)),
                        edits: &edits, checkCancellation: checkCancellation)
    return edits.reversed()
}

private struct WordAlignment {
    let source: [Int]
    let target: [Int]
    let unit: Int
    let sameInterval: ((Int, Int) -> Bool)?

    private static let maxTraceCells = 512 * 1024
    private enum Step: UInt8 { case same, replace, remove, insert }
    private enum Result {
        case widen
        case done
        case split(source: Int, target: Int, firstEdits: Int, secondEdits: Int)
    }

    // An optimal path takes at most max(n,m) edits. Scan wider until the
    // cost proves the band contains every optimal path, ties included.
    func trace(_ a: Range<Int>, _ b: Range<Int>, budget: Int, edits: inout [WordEdit],
               checkCancellation: () throws -> Void) rethrows {
        try checkCancellation()
        guard budget > 0 else { return }
        if a.isEmpty || b.isEmpty {
            for i in a.reversed() { edits.append(WordEdit(source: i..<(i + 1), target: b)) }
            for j in b.reversed() { edits.append(WordEdit(source: a, target: j..<(j + 1))) }
            return
        }
        let ceiling = max(a.count, b.count)
        var bound = min(ceiling, budget)
        while true {
            switch try scan(a, b, bound: bound, edits: &edits, checkCancellation: checkCancellation) {
            case .widen:
                bound = min(ceiling, bound * 3)
            case .done:
                return
            case .split(let i, let j, let first, let second):
                // Follow the original traceback from the end. Every subpath
                // also minimizes cost with the same backwards tie order.
                try trace(i..<a.upperBound, j..<b.upperBound, budget: second,
                          edits: &edits, checkCancellation: checkCancellation)
                try trace(a.lowerBound..<i, b.lowerBound..<j, budget: first,
                          edits: &edits, checkCancellation: checkCancellation)
                return
            }
        }
    }

    private func scan(_ a: Range<Int>, _ b: Range<Int>, bound: Int, edits: inout [WordEdit],
                      checkCancellation: () throws -> Void) rethrows -> Result {
        let n = a.count, m = b.count
        // At (i,j) at least |j-i| + |(m-n)-(j-i)| edits are needed just
        // for the two length differences. Outside this band that exceeds bound.
        let slack = (bound - abs(m - n)) / 2
        let below = slack + max(0, n - m), above = slack + max(0, m - n)
        let width = min(m, below + above + 1)
        let small = n == 1 || n <= Self.maxTraceCells / width
        var path = [Step](repeating: .same, count: small ? n * width : 0)
        // For a larger band, propagate the exact column on the middle row
        // from each chosen predecessor. This keeps diagonal/remove/insert
        // ties intact and costs only three linear rows, released before recursion.
        let middle = n / 2
        var owners = small ? [] : Array(0...m)
        var midpoint = [Int]()
        let infinity = Int.max / 2
        var row = [Int](repeating: infinity, count: m + 1)
        for j in 0...min(m, above) { row[j] = j * unit }
        for i in 1...n {
            if i % 32 == 1 {
                try checkCancellation()
                // No continuation can undo a prefix edit. Stop a failed
                // narrow attempt before tracing the remainder of a meeting.
                let active = max(0, i - 1 - below)...min(m, i - 1 + above)
                if !row[active].contains(where: { $0 <= bound * unit }) { return .widen }
            }
            let lo = max(1, i - below), hi = min(m, i + above)
            var diagonal = row[lo - 1]
            var owner = small ? 0 : owners[lo - 1]
            var left = i <= below ? i * unit : infinity
            row[0] = left
            let x = a.lowerBound + i - 1
            let key = source[x]
            let offset = (i - 1) * width - lo
            for j in lo...hi {
                let up = row[j]
                let y = b.lowerBound + j - 1
                let same = key == target[y]
                var cost = diagonal + (same ? 0 : unit)
                if same, sameInterval?(x, y) == true { cost -= 1 }
                var step = same ? Step.same : .replace
                if up + unit < cost {
                    cost = up + unit
                    step = .remove
                }
                if left + unit < cost {
                    cost = left + unit
                    step = .insert
                }
                if small {
                    path[offset + j] = step
                } else if i > middle {
                    let old = owners[j]
                    switch step {
                    case .same, .replace: owners[j] = owner
                    case .insert: owners[j] = owners[j - 1]
                    case .remove: break
                    }
                    owner = old
                }
                row[j] = cost
                left = cost
                diagonal = up
            }
            if !small && i == middle { midpoint = row }
        }
        // Every edit outweighs all possible timing credits combined.
        guard row[m] <= bound * unit else { return .widen }
        if !small {
            let column = owners[m]
            func count(_ score: Int) -> Int { (score + unit - 1) / unit }
            return .split(source: a.lowerBound + middle, target: b.lowerBound + column,
                          firstEdits: count(midpoint[column]),
                          secondEdits: count(row[m] - midpoint[column]))
        }
        var i = n, j = m
        while i > 0 || j > 0 {
            let step: Step
            if i == 0 { step = .insert }
            else if j == 0 { step = .remove }
            else { step = path[(i - 1) * width + j - max(1, i - below)] }
            let endI = i, endJ = j
            if step != .insert { i -= 1 }
            if step != .remove { j -= 1 }
            if step != .same {
                edits.append(WordEdit(source: (a.lowerBound + i)..<(a.lowerBound + endI),
                                      target: (b.lowerBound + j)..<(b.lowerBound + endJ)))
            }
        }
        return .done
    }
}
