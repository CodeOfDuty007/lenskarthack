struct WordEdit {
    let source: Range<Int>
    let target: Range<Int>
}

/// Levenshtein alignment with one byte of traceback per cell. Prefer the
/// diagonal on ties after favoring matches supported by source timing.
/// Optional scoring aliases consume two words on one
/// side only, preserving the original reference count even for deletions.
func wordEdits(_ source: [String], _ target: [String],
               sourcePairs: [Int: String] = [:], targetPairs: [Int: String] = [:],
               sameInterval: ((Int, Int) -> Bool)? = nil) -> [WordEdit] {
    enum Step: UInt8 { case same, replace, remove, insert, sourcePair, targetPair }
    let width = target.count + 1
    var path = Array(repeating: Step.same, count: (source.count + 1) * width)
    // One edit must always outweigh every possible timing tie-break combined.
    let unit = sameInterval == nil ? 1 : min(source.count, target.count) + 1
    var previous = (0...target.count).map { $0 * unit }
    var older = previous
    var row = previous
    for j in target.indices { path[j + 1] = .insert }
    for i in 1..<(source.count + 1) {
        row[0] = i * unit
        path[i * width] = .remove
        let sourcePair = sourcePairs[i]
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
            if i >= 2, sourcePair == target[j - 1], older[j - 1] < cost {
                cost = older[j - 1]
                step = .sourcePair
            }
            if j >= 2, !targetPairs.isEmpty, targetPairs[j] == source[i - 1], previous[j - 2] < cost {
                cost = previous[j - 2]
                step = .targetPair
            }
            row[j] = cost
            path[i * width + j] = step
        }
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
        case .sourcePair:
            i -= 2
            j -= 1
        case .targetPair:
            i -= 1
            j -= 2
        }
        if step == .replace || step == .remove || step == .insert {
            edits.append(WordEdit(source: i..<endI, target: j..<endJ))
        }
    }
    return edits.reversed()
}
