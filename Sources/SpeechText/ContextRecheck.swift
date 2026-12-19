import MeetingContract

extension RecognizedToken {
    var endsClause: Bool {
        guard let last = text.last(where: { !$0.isWhitespace }) else { return false }
        return ".!?;।॥".contains(last)
    }
}

/// Plans recognition on the original audio only. A voice recheck requires
/// separate evidence that the audio belongs to a single speaker.
public enum ContextRecheck {
    /// Supply the recognizer's full clause or the wider promise interval
    /// (which can cross punctuation). Include the disputed audio even when
    /// a decode moved its boundaries or deleted it from the final text.
    /// Pad the combined span by 2,000 ms on each side, clipped to capture.
    public static func window(disputed: Range<Int>, promise: Range<Int>, capture: Range<Int>) -> Range<Int>? {
        guard capture.lowerBound >= 0, !capture.isEmpty, !promise.isEmpty, !disputed.isEmpty,
              capture.overlaps(disputed), capture.overlaps(promise) else { return nil }

        let start = max(capture.lowerBound, min(disputed.lowerBound, promise.lowerBound))
        let end = min(capture.upperBound, max(disputed.upperBound, promise.upperBound))
        let left = start - min(2_000, start - capture.lowerBound)
        let right = end + min(2_000, capture.upperBound - end)
        return left..<right
    }

    /// Without a supplied promise, use the entire enclosing clause in each
    /// available reading. Never infer word timing from the number of tokens.
    static func window(for dispute: RecognitionChange, draft: [RecognizedToken], final: [RecognizedToken],
                       capture: Range<Int>) -> Range<Int>? {
        var readings = Readings(draft: draft, final: final)
        return readings.window(for: dispute, capture: capture)
    }

    /// Edits arrive in reading order. Keep just the last complete clause
    /// on each side so a long passage without punctuation is scanned once.
    struct Readings {
        private var draft: Reading
        private var final: Reading

        init(draft: [RecognizedToken], final: [RecognizedToken]) {
            self.draft = Reading(tokens: draft)
            self.final = Reading(tokens: final)
        }

        mutating func window(for dispute: RecognitionChange, capture: Range<Int>) -> Range<Int>? {
            guard let disputed = dispute.audioSpan else { return nil }
            let spans = [draft.clause(dispute.draftRange), final.clause(dispute.finalRange)].compactMap { $0 }
            guard let left = spans.map(\.lowerBound).min(), let right = spans.map(\.upperBound).max()
            else { return nil }
            return ContextRecheck.window(disputed: disputed, promise: left..<right, capture: capture)
        }
    }

    private struct Reading {
        let tokens: [RecognizedToken]
        var cached: (range: Range<Int>, span: Range<Int>?)?

        mutating func clause(_ range: Range<Int>) -> Range<Int>? {
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= tokens.count else { return nil }
            if let cached, cached.range.lowerBound <= range.lowerBound, range.upperBound <= cached.range.upperBound {
                return cached.span
            }
            var start = range.lowerBound, end = range.upperBound
            while start > 0 && !tokens[start - 1].endsClause { start -= 1 }
            while end < tokens.count && !tokens[end - 1].endsClause { end += 1 }
            var left = Int.max, right = 0
            for token in tokens[start..<end] {
                guard let span = token.interval else { continue }
                left = min(left, span.lowerBound)
                right = max(right, span.upperBound)
            }
            let span = left < right ? left..<right : nil
            // A change can cross punctuation. Its union is appropriate for
            // this edit only, never for an edit inside just the last clause.
            if !tokens[range].dropLast().contains(where: \.endsClause) {
                cached = (start..<end, span)
            }
            return span
        }
    }
}
