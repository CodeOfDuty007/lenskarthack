import Foundation
import MeetingContract

/// One contiguous draft/final difference. Readings contain original speech
/// and must stay out of diagnostics. An empty reading denotes a missing span.
public struct RecognitionDispute: Equatable, Sendable {
    /// In priority order for changes that affect more than one category.
    public enum Category: CaseIterable, Hashable, Sendable {
        case negation, weekday, time, number
        /// Possible task object, name or other changed content.
        case objectWord
    }

    /// Final IDs in transcript order. Deletions use adjacent surviving words
    /// in the draft clause. A completely missing clause may have no anchor.
    public let wordIDs: [WordID]
    public let draftReading: String
    public let finalReading: String
    public let categories: Set<Category>
    public var category: Category {
        Category.allCases.first(where: categories.contains) ?? .objectWord
    }

    /// Half-open capture milliseconds for a recognition retry, nil without
    /// usable audio bounds. This span may contain more than one speaker.
    public let recheckWindow: Range<Int>?
}

/// Immutable text for speaker attribution. Only final tokens supply words.
public struct FinalText: Equatable, Sendable {
    /// Separators are not encoded in Word.text. Keep attached punctuation
    /// and source script. Turn rendering inserts a single space between
    /// words and none before punctuation-only tokens.
    public let words: [Word]
    /// Anonymous diagnostic count for final inputs omitted before assigning IDs.
    public let droppedWhitespaceTokenCount: Int
    public let disputes: [RecognitionDispute]
    /// Unreliable decoder wording is independent of a competing caption.
    public let uncertainWordIDs: Set<WordID>

    /// Meeting-local IDs to flag when building turns.
    public var disputedWordIDs: Set<WordID> {
        Set(disputes.flatMap(\.wordIDs))
    }

    /// Merge these into word review reasons independently of speaker status.
    public var wordReviewReasons: [WordID: [ReviewReason]] {
        var reasons = Dictionary(uniqueKeysWithValues: disputedWordIDs.map { ($0, [ReviewReason.draftFinalDisagreement]) })
        for id in uncertainWordIDs { reasons[id,default:[]].append(.unclearWords) }
        return reasons
    }
}

/// Converts one meeting's final decode to contract words and review evidence.
public struct FinalTextBuilder {
    /// Supply one token per word or indivisible fragment. Shared segment
    /// bounds stay shared. IDs are one-based positions in the ordered final
    /// decode and independent of draft revisions. An empty preview supplies
    /// no comparison evidence.
    public static func build(final: [RecognizedToken], drafts: [RecognizedToken],
                             captureDurationMS: Int) -> FinalText {
        build(final: final, drafts: drafts, captureDurationMS: captureDurationMS, checkCancellation: {})
    }

    package static func build(final: [RecognizedToken], drafts: [RecognizedToken],
                              captureDurationMS: Int, previewWindows: [Range<Int>] = [],
                              checkCancellation: () throws -> Void) rethrows -> FinalText {
        try checkCancellation()
        let orderedFinal = ordered(final)
        let dropped = final.count - orderedFinal.count
        var uncertain = Set<WordID>()
        let words = orderedFinal.enumerated().map { index, token in
            let id = "w\(index + 1)"
            if token.uncertainWording == true { uncertain.insert(id) }
            return Word(id: id, text: token.text, startMS: token.startMS, endMS: token.endMS,
                 timingQuality: token.interval == nil ? .unknown : token.timing)
        }
        let draft = ordered(drafts)
        guard !draft.isEmpty else {
            return FinalText(words: words, droppedWhitespaceTokenCount: dropped, disputes: [], uncertainWordIDs: uncertain)
        }
        let capture = 0..<max(0, captureDurationMS)
        // The final decoder also hears speech recorded while captions were
        // hidden. Never compare across that hole or classify a whole unseen
        // date, name or negation as an argument with a visible caption.
        let runs = comparisonRuns(draft: draft, final: orderedFinal, windows: previewWindows)
        var disputes = [RecognitionDispute]()
        for (before, after) in runs where !before.isEmpty {
            try checkCancellation()
            let left = before == draft.indices ? draft : Array(draft[before])
            let right = after == orderedFinal.indices ? orderedFinal : Array(orderedFinal[after])
            let changes = try RecognitionReview.disputes(draft: left, final: right,
                                                         checkCancellation: checkCancellation)
            var readings = ContextRecheck.Readings(draft: left, final: right)
            for change in changes {
                try checkCancellation()
                let local = change.affectedRange(in: left)
                let affected = (after.lowerBound + local.lowerBound)..<(after.lowerBound + local.upperBound)
                disputes.append(RecognitionDispute(
                    wordIDs: words[affected].map(\.id),
                    draftReading: reading(change.draft),
                    finalReading: reading(change.final),
                    categories: change.kinds,
                    recheckWindow: readings.window(for: change, capture: capture)
                ))
            }
        }
        return FinalText(words: words, droppedWhitespaceTokenCount: dropped, disputes: disputes, uncertainWordIDs: uncertain)
    }

    /// Match each decoded window to contiguous ranges of the same ordered
    /// arrays used for the transcript. Only exclude a token if its measured
    /// bounds put it outside the window. Preserve boundary overlaps, unknown
    /// timestamps and every draft. No clock evidence means a full comparison.
    private static func comparisonRuns(draft: [RecognizedToken], final: [RecognizedToken],
                                       windows: [Range<Int>]) -> [(Range<Int>,Range<Int>)] {
        let full = [(draft.indices,final.indices)]
        guard !windows.isEmpty, !final.isEmpty else { return full }
        if windows.count == 1, let first = windows.first, first.lowerBound == 0,
           let end = final.last?.interval?.lowerBound, end < first.upperBound { return full }
        func slices(_ tokens: [RecognizedToken]) -> [Range<Int>] {
            var cursor = 0
            return windows.map { window in
                while cursor < tokens.count, let time = tokens[cursor].interval,
                      time.upperBound <= window.lowerBound { cursor += 1 }
                let start = cursor
                while cursor < tokens.count {
                    if let time = tokens[cursor].interval, time.lowerBound >= window.upperBound { break }
                    cursor += 1
                }
                return start..<cursor
            }
        }
        let source = slices(draft)
        guard source.reduce(0, { $0 + $1.count }) == draft.count else { return full }
        // With no reliable timestamp, assigning a word to a visible run could
        // change its owner or conceal an actual correction at a boundary.
        if windows.count > 1 && (!draft.contains { $0.interval != nil } || !final.contains { $0.interval != nil }) {
            return full
        }
        return Array(zip(source,slices(final)))
    }

    /// Match Turn.ordered by sorting known starts stably in their own slots.
    private static func ordered(_ input: [RecognizedToken]) -> [RecognizedToken] {
        var tokens = input.compactMap { token -> RecognizedToken? in
            var cleaned = token
            cleaned.text = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.text.isEmpty ? nil : cleaned
        }
        WhisperTokenMerger.anchorFallbacks(&tokens)
        let slots = tokens.indices.filter { (tokens[$0].startMS ?? -1) >= 0 }
        let sorted = slots.sorted { tokens[$0].startMS! < tokens[$1].startMS! }
        var result = tokens
        for (slot, index) in zip(slots, sorted) { result[slot] = tokens[index] }
        return result
    }
}

private extension RecognitionChange {
    /// For deletions, the unchanged words on either side of the edit are
    /// aligned. Avoid attaching a review reason across a sentence boundary.
    func affectedRange(in source: [RecognizedToken]) -> Range<Int> {
        guard finalRange.isEmpty else { return finalRange }
        let index = finalRange.lowerBound
        let hasLeft = draftRange.lowerBound > 0 && !source[draftRange.lowerBound - 1].endsClause
        let hasRight = draftRange.upperBound < source.count && draft.last?.endsClause == false
        return (hasLeft ? index - 1 : index)..<(hasRight ? index + 1 : index)
    }
}
