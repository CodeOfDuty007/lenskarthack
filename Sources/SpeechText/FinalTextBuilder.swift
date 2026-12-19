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

    /// Meeting-local IDs to flag when building turns.
    public var disputedWordIDs: Set<WordID> {
        Set(disputes.flatMap(\.wordIDs))
    }

    /// Merge these into word review reasons independently of speaker status.
    public var wordReviewReasons: [WordID: [ReviewReason]] {
        Dictionary(uniqueKeysWithValues: disputedWordIDs.map { ($0, [.draftFinalDisagreement]) })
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
        let orderedFinal = ordered(final)
        let dropped = final.count - orderedFinal.count
        let words = orderedFinal.enumerated().map { index, token in
            Word(id: "w\(index + 1)", text: token.text, startMS: token.startMS, endMS: token.endMS,
                 timingQuality: token.interval == nil ? .unknown : token.timing)
        }
        let draft = ordered(drafts)
        guard !draft.isEmpty else {
            return FinalText(words: words, droppedWhitespaceTokenCount: dropped, disputes: [])
        }
        let capture = 0..<max(0, captureDurationMS)
        let changes = RecognitionReview.disputes(draft: draft, final: orderedFinal)
        let disputes = changes.map { change in
            let affected = change.affectedRange(in: draft)
            return RecognitionDispute(
                wordIDs: words[affected].map(\.id),
                draftReading: reading(change.draft),
                finalReading: reading(change.final),
                categories: change.kinds,
                recheckWindow: ContextRecheck.window(for: change, draft: draft, final: orderedFinal,
                                                     capture: capture)
            )
        }
        return FinalText(words: words, droppedWhitespaceTokenCount: dropped, disputes: disputes)
    }

    /// Match Turn.ordered by sorting known starts stably in their own slots.
    private static func ordered(_ input: [RecognizedToken]) -> [RecognizedToken] {
        let tokens = input.compactMap { token -> RecognizedToken? in
            var cleaned = token
            cleaned.text = token.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.text.isEmpty ? nil : cleaned
        }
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
