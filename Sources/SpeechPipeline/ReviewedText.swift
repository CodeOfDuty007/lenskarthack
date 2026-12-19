import MeetingContract
import SpeechText

/// Compare once, before any fallible speaker work. Only the final decode
/// supplies Word values, including when it supplied just a prefix.
struct ReviewedText {
    let text: FinalText
    private let drafts: [RecognizedToken]
    private let duration: Int

    init(tokens: [RecognizedToken], drafts: [RecognizedToken], duration: Int, trace: RunTrace?) {
        self.drafts = drafts
        self.duration = duration
        // Avoid anchoring disputes to punctuation that will be discarded.
        let final = tokens.contains { Word.hasSpeech($0.text) } ? tokens : []
        text = FinalTextBuilder.build(final: final, drafts: drafts, captureDurationMS: duration)
        trace?.reviewed(text.disputes, unconfirmedSpeech: !hasWords && hadPreview)
    }

    var hasWords: Bool { !text.words.isEmpty }
    var hadPreview: Bool { drafts.contains { Word.hasSpeech($0.text) } }

    func noWords(preview: LiveSnapshot? = nil) -> TranscriptParts {
        var items = reviews(near: [])
        if hadPreview {
            let reading = preview.map { $0.stableText + $0.draftText }.flatMap { Word.hasSpeech($0) ? $0 : nil }
            items.append(TranscriptReviewItem(id: "preview", category: .unconfirmedSpeech,
                recheckWindow: duration > 0 ? 0..<duration : nil,
                draftReading: reading ?? drafts.map(\.text).joined(separator: " "), finalReading: ""))
        }
        return TranscriptParts(words: [], turns: [], speakerIDs: [], reviewItems: items)
    }

    func unresolved(unclear: Bool = false) -> TranscriptParts {
        let disputed = text.disputedWordIDs
        let turns = text.words.map { word in
            var reasons: [ReviewReason] = unclear ? [.unclearWords] : []
            if disputed.contains(word.id) { reasons.append(.draftFinalDisagreement) }
            return Turn(id: "t-\(word.id)", startMS: word.startMS, endMS: word.endMS,
                        wordIDs: [word.id], text: word.text, status: .unresolved,
                        wordReviewReasons: reasons, speakerReviewReasons: [.insufficientEvidence])
        }
        return TranscriptParts(words: text.words, turns: turns, speakerIDs: [], reviewItems: reviews(near: turns))
    }

    /// A custom stage can use its own IDs but must preserve the source tokens.
    func applyingReview(to parts: TranscriptParts) throws -> TranscriptParts {
        guard parts.words.map(\.text) == text.words.map(\.text) else { throw SpeechFailure.attributionFailed }
        let disputed = text.disputedWordIDs
        let ids = Set(zip(text.words, parts.words).compactMap { disputed.contains($0.id) ? $1.id : nil })
        let turns = parts.turns.map { turn in
            guard !ids.isDisjoint(with: turn.wordIDs),
                  !turn.wordReviewReasons.contains(.draftFinalDisagreement) else { return turn }
            return Turn(id: turn.id, startMS: turn.startMS, endMS: turn.endMS, wordIDs: turn.wordIDs,
                        text: turn.text, speakerID: turn.speakerID, status: turn.status, overlap: turn.overlap,
                        wordReviewReasons: turn.wordReviewReasons + [.draftFinalDisagreement],
                        speakerReviewReasons: turn.speakerReviewReasons)
        }
        return TranscriptParts(words: parts.words, turns: turns, speakerIDs: parts.speakerIDs,
                               reviewItems: parts.reviewItems + reviews(near: turns))
    }

    func reviews(near turns: [Turn]) -> [TranscriptReviewItem] {
        var items: [TranscriptReviewItem] = []
        var cursor = 0
        for (index, dispute) in text.disputes.enumerated() where dispute.wordIDs.isEmpty {
            let nearest = neighbours(of: dispute, in: turns, cursor: &cursor)
            for kind in RecognitionDispute.Category.allCases where dispute.categories.contains(kind) {
                let category: TranscriptReviewItem.Category
                switch kind {
                case .negation: category = .negation
                case .weekday: category = .weekday
                case .time: category = .time
                case .number: category = .number
                case .objectWord: category = .objectWord
                }
                items.append(TranscriptReviewItem(id: "review-\(index + 1)-\(category.rawValue)",
                    category: category, recheckWindow: dispute.recheckWindow,
                    draftReading: dispute.draftReading, finalReading: dispute.finalReading, nearestTurnIDs: nearest))
            }
        }
        return items
    }

    // Recheck windows include context on both sides. Locate the deleted
    // reading itself so a window clipped at capture start doesn't shift links.
    private func neighbours(of dispute: RecognitionDispute, in turns: [Turn], cursor: inout Int) -> [TurnID] {
        let target = dispute.draftReading.filter { !$0.isWhitespace }
        guard !turns.isEmpty, !target.isEmpty else { return [] }
        for index in cursor..<drafts.count {
            var remaining = target[...]
            for end in index..<drafts.count {
                let fragment = drafts[end].text.filter { !$0.isWhitespace }
                guard remaining.hasPrefix(fragment) else { break }
                remaining = remaining.dropFirst(fragment.count)
                guard remaining.isEmpty else { continue }
                guard let startMS = drafts[index].startMS, let endMS = drafts[end].endMS,
                      startMS >= 0, startMS < endMS,
                      dispute.recheckWindow?.overlaps(startMS..<endMS) != false else { break }
                cursor = end + 1
                let crossing = turns.filter { ($0.startMS ?? .max) < endMS && ($0.endMS ?? .min) > startMS }
                if !crossing.isEmpty { return crossing.map(\.id) }
                let before = turns.last { ($0.endMS ?? .max) <= startMS }
                let after = turns.first { ($0.startMS ?? .min) >= endMS }
                return [before?.id, after?.id].compactMap { $0 }
            }
        }
        return []
    }
}
