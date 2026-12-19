import MeetingContract

/// Punctuation travels with a lexical occurrence without consuming an
/// alignment column. Keep the actual tokens for rendering and final review.
struct CaptionUnit: Sendable {
    let key: String
    var pieces: [RecognizedToken]
    // Bounds for the next alignment may move even after the displayed
    // pieces and their original evidence have been committed.
    var interval: Range<Int>?
    var window: Range<Int>
    var sequence: Int
    var confirmed = false

    static func hypothesis(_ tokens: [RecognizedToken], window: Range<Int>, sequence: Int) -> [Self] {
        var result: [Self] = []
        var leading: [RecognizedToken] = []
        for token in tokens {
            let key = lexicalWords(token.text).joined(separator: " ")
            if key.isEmpty {
                if result.isEmpty { leading.append(token) }
                else { result[result.count - 1].pieces.append(token) }
                continue
            }
            result.append(Self(key: key, pieces: leading + [token], interval: token.interval,
                               window: window, sequence: sequence))
            leading = []
        }
        return result
    }
}

/// Minimum-edit alignment of the overlapping sequences. Insertions,
/// omissions and substitutions cost one edit. An edge outside the shared
/// window costs half an edit so a rolling suffix can align to a new prefix.
/// Prefer more lexical matches on ties, then matching audio intervals.
enum CaptionAlignment {
    enum Step { case match, substitute, retain, insert }

    private struct Cost: Comparable {
        var edits = 0
        var matches = 0
        var timed = 0

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.edits != rhs.edits { return lhs.edits < rhs.edits }
            if lhs.matches != rhs.matches { return lhs.matches > rhs.matches }
            return lhs.timed > rhs.timed
        }

        func adding(_ cost: Int) -> Self {
            Self(edits: edits + cost, matches: matches, timed: timed)
        }
    }

    static func steps(_ old: ArraySlice<CaptionUnit>, _ new: [CaptionUnit],
                      sliding: Bool, extending: Bool) -> [Step] {
        let width = new.count + 1
        var path = Array(repeating: Step.insert, count: (old.count + 1) * width)
        var previous = (0...new.count).map { Cost(edits: 2 * $0) }
        var row = previous
        for (index, a) in old.enumerated() {
            let i = index + 1
            path[i * width] = .retain
            row[0] = previous[0].adding(sliding ? 1 : 2)
            for (column, b) in new.enumerated() {
                let j = column + 1
                let equal = a.key == b.key
                var best = previous[column].adding(equal ? 0 : 2)
                var step: Step = equal ? .match : .substitute
                if equal { best.matches += 1 }
                if let x = a.interval, let y = b.interval, x.overlaps(y) { best.timed += 1 }
                let keep = previous[j].adding(2)
                if keep < best {
                    best = keep
                    step = .retain
                }
                let append = row[column].adding(extending && i == old.count ? 1 : 2)
                // If shifting both edges makes an unanchored replacement
                // and an append equally cheap, retain the earlier evidence.
                let unanchored = sliding && extending && best.matches == 0 && best.timed == 0
                if append < best || (append == best && unanchored) {
                    best = append
                    step = .insert
                }
                row[j] = best
                path[i * width + j] = step
            }
            swap(&previous, &row)
        }

        var i = old.count, j = new.count
        var result: [Step] = []
        while i > 0 || j > 0 {
            let step = path[i * width + j]
            result.append(step)
            if step != .insert { i -= 1 }
            if step != .retain { j -= 1 }
        }
        return result.reversed()
    }
}
