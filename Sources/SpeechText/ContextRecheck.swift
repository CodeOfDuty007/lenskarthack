/// Plans recognition on the original audio only. A voice recheck requires
/// separate evidence that the audio belongs to a single speaker.
public enum ContextRecheck {
    /// Supply the recognizer's full clause or the wider promise interval
    /// (which can cross punctuation). Include the disputed audio even when
    /// a decode moved its boundaries or deleted it from the final text.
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
    static func window(for dispute: RecognitionDispute, draft: [TimedToken], final: [TimedToken],
                       capture: Range<Int>) -> Range<Int>? {
        func clause(_ tokens: [TimedToken], _ range: Range<Int>) -> Range<Int>? {
            guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= tokens.count else { return nil }
            func endsClause(_ token: TimedToken) -> Bool {
                guard let last = token.text.last(where: { !$0.isWhitespace }) else { return false }
                return ".!?;।॥".contains(last)
            }
            var start = range.lowerBound, end = range.upperBound
            while start > 0 && !endsClause(tokens[start - 1]) { start -= 1 }
            while end < tokens.count && !endsClause(tokens[end - 1]) { end += 1 }
            guard let left = tokens[start].interval, let right = tokens[end - 1].interval,
                  left.lowerBound < right.upperBound else { return nil }
            return left.lowerBound..<right.upperBound
        }
        let spans = [clause(draft, dispute.draftRange), clause(final, dispute.finalRange)].compactMap { $0 }
        guard let disputed = dispute.audioSpan, let left = spans.map(\.lowerBound).min(),
              let right = spans.map(\.upperBound).max() else { return nil }
        return window(disputed: disputed, promise: left..<right, capture: capture)
    }
}
