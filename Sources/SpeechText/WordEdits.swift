struct WordEdit {
    let source: Range<Int>
    let target: Range<Int>
}

struct AmountSpan {
    let start: Int
    let value: String
    let symbol: String?
}

/// Levenshtein alignment with one byte of traceback per cell. Prefer the
/// diagonal on ties after favoring matches supported by source timing.
/// Scoring alone permits an amount (factor, scale, currency) to consume
/// up to three words on either side. Keep sparse traceback for these jumps.
func wordEdits(_ source: [String], _ target: [String],
               sourceAmounts: [Int: [AmountSpan]] = [:], targetAmounts: [Int: [AmountSpan]] = [:],
               sameInterval: ((Int, Int) -> Bool)? = nil) -> [WordEdit] {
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
