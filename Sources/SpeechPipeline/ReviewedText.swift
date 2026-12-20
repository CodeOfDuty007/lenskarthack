import MeetingContract
import SpeechText

/// Compare once, before any fallible speaker work. Only the final decode
/// supplies Word values, including when it supplied just a prefix.
struct ReviewedText {
    let text: FinalText
    private let drafts: [RecognizedToken]
    private let duration: Int

    init(tokens: [RecognizedToken], drafts: [RecognizedToken], duration: Int, trace: RunTrace?) {
        self.init(tokens: tokens, drafts: drafts, duration: duration, trace: trace, checkCancellation: {})
    }

    init(tokens: [RecognizedToken], drafts: [RecognizedToken], duration: Int, trace: RunTrace?,
         windows: [Range<Int>] = [], checkCancellation: () throws -> Void) rethrows {
        self.drafts = drafts
        self.duration = duration
        // Avoid anchoring disputes to punctuation that will be discarded.
        let final = tokens.contains { Word.hasSpeech($0.text) } ? tokens : []
        text = try FinalTextBuilder.build(final: final, drafts: drafts, captureDurationMS: duration,
                                          previewWindows: windows, checkCancellation: checkCancellation)
        trace?.reviewed(text.disputes, unconfirmedSpeech: !hasWords && hadPreview)
    }

    var hasWords: Bool { !text.words.isEmpty }
    var hadPreview: Bool { drafts.contains { Word.hasSpeech($0.text) } }

    /// The rolling caption often ends early and rewrites filler words. Only
    /// materially competing readings should hold a task for user review.
    /// Keep the raw comparisons available for diagnostics.
    static func needsReview(_ dispute: RecognitionDispute) -> Bool {
        guard dispute.categories == [.objectWord] else { return true }
        let skip: Set<String> = ["a","an","the","uh","um","erm","umm","okay","ok","then","well","also","actually"]
        let equivalents = ["photo":"photograph","photos":"photographs","pics":"pictures","docs":"documents",
                           "doc":"document","ppt":"presentation","mailing":"emailing"]
        func content(_ text: String) -> [String] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.compactMap { token in
                let value = String(token)
                return skip.contains(value) ? nil : equivalents[value] ?? value
            }
        }
        let preview = content(dispute.draftReading)
        let final = content(dispute.finalReading)
        // New final-only words after the last caption aren't an alternate
        // reading. Never ignore a lost clause, negation, number or date here.
        return !preview.isEmpty && preview != final
    }

    var materialWordIDs: Set<WordID> {
        Set(text.disputes.filter(Self.needsReview).flatMap(\.wordIDs))
    }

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

    /// Preserve speaker attribution when only the reading is unreliable.
    func withWordingReview(_ turns: [Turn], customWords: [Word]? = nil) -> [Turn] {
        var flagged = text.uncertainWordIDs
        guard !flagged.isEmpty else { return turns }
        if let customWords {
            let source = flagged
            flagged = Set(zip(text.words,customWords).compactMap { source.contains($0.id) ? $1.id : nil })
        }
        return turns.map { turn in
            guard !flagged.isDisjoint(with:turn.wordIDs), !turn.wordReviewReasons.contains(.unclearWords) else { return turn }
            return Turn(id: turn.id, startMS: turn.startMS, endMS: turn.endMS, wordIDs: turn.wordIDs,
                        text: turn.text, speakerID: turn.speakerID, status: turn.status, overlap: turn.overlap,
                        wordReviewReasons: turn.wordReviewReasons + [.unclearWords],
                        speakerReviewReasons: turn.speakerReviewReasons)
        }
    }

    func unresolved(unclear: Bool = false) -> TranscriptParts {
        let disputed = text.disputedWordIDs
        // Failure to assign a speaker must not expand a conversation into
        // thousands of one-word UI rows. Keep each word and its exact timing
        // underneath short, explicitly unattributed phrases. Split at pauses,
        // sentence endings, unknown timing boundaries and disputed readings.
        var turns: [Turn] = []
        var phrase: [Word] = []
        func flush() {
            guard let first = phrase.first, let last = phrase.last else { return }
            var reasons: [ReviewReason] = unclear ? [.unclearWords] : []
            if disputed.contains(first.id) { reasons.append(.draftFinalDisagreement) }
            turns.append(Turn(id:"t-\(first.id)", startMS:first.startMS, endMS:last.endMS,
                              wordIDs:phrase.map(\.id), text:phrase.map(\.text).joined(separator:" "),
                              status:.unresolved, wordReviewReasons:reasons,
                              speakerReviewReasons:[.insufficientEvidence]))
            phrase.removeAll(keepingCapacity:true)
        }
        for word in text.words {
            if let last = phrase.last {
                let boundary = last.text.last.map { ".?!।॥".contains($0) } ?? false
                let pause: Bool
                if let start = word.startMS, let end = last.endMS {
                    pause = start >= end && start - end >= 800
                } else {
                    pause = (last.endMS == nil) != (word.startMS == nil)
                }
                if boundary || pause || phrase.count == 24 || disputed.contains(last.id) != disputed.contains(word.id) {
                    flush()
                }
            }
            phrase.append(word)
        }
        flush()
        return TranscriptParts(words: text.words, turns: withWordingReview(turns), speakerIDs: [], reviewItems: reviews(near: turns))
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
        return TranscriptParts(words: parts.words, turns: withWordingReview(turns, customWords: parts.words), speakerIDs: parts.speakerIDs,
                               reviewItems: parts.reviewItems + reviews(near: turns))
    }

    func reviews(near turns: [Turn]) -> [TranscriptReviewItem] {
        var items: [TranscriptReviewItem] = []
        var cursor = 0
        for (index, dispute) in text.disputes.enumerated() where dispute.wordIDs.isEmpty && Self.needsReview(dispute) {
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
