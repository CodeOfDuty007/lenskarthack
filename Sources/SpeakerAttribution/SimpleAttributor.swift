import MeetingContract

/// Diarizer-first attribution. Every word gets the speaker whose segments
/// overlap it most (nearest segment if none; untimed words follow the previous
/// word). Consecutive same-speaker words form a turn. Short islands between two
/// turns of one speaker are folded in. Overlap is a flag, never a split.
public struct SimpleAttributor: Sendable {
    public var maxIslandWords: Int
    public var maxIslandMS: Int

    public init(maxIslandWords: Int = 2, maxIslandMS: Int = 1_000) {
        self.maxIslandWords = maxIslandWords
        self.maxIslandMS = maxIslandMS
    }

    private struct Draft {
        var speaker: String?
        var words: [Word]
        var overlap: Bool
        var startMS: Int? { words.compactMap(\.startMS).min() }
        var endMS: Int? { words.compactMap(\.endMS).max() }
    }

    public func attribute(words: [Word], segments: [DiarizationSegment],
                          disputedWordIDs: Set<WordID> = []) -> (turns: [Turn], speakerIDs: [SpeakerID]) {
        let ordered = Word.ordered(words)
        let segs = segments.filter { $0.endMS > $0.startMS }

        // 1. One label per word.
        var drafts: [Draft] = []
        // A leading untimed word has no predecessor. Seed it from the first
        // segment so only an empty diarization leaves words unresolved.
        var previous = segs.first?.localSpeaker
        for word in ordered {
            var label = previous
            var overlap = false
            if let s = word.startMS, let e = word.endMS, e > s, !segs.isEmpty {
                var covered: [String: Int] = [:]
                var labels: [String] = []
                for seg in segs {
                    let ms = min(e, seg.endMS) - max(s, seg.startMS)
                    guard ms > 0 else { continue }
                    if covered[seg.localSpeaker] == nil { labels.append(seg.localSpeaker) }
                    covered[seg.localSpeaker, default: 0] += ms
                }
                // Resolve ties in segment order, independently of dictionary hashing.
                if let best = labels.max(by: { covered[$0, default: 0] < covered[$1, default: 0] }) {
                    label = best
                    let half = (e - s) / 2 + (e - s) % 2
                    overlap = covered.values.filter { $0 >= half }.count > 1
                } else {
                    let mid = s + (e - s) / 2
                    label = segs.min(by: { distance(mid, $0) < distance(mid, $1) })?.localSpeaker
                }
            }
            previous = label
            if let last = drafts.indices.last, drafts[last].speaker == label {
                drafts[last].words.append(word)
                drafts[last].overlap = drafts[last].overlap || overlap
            } else {
                drafts.append(Draft(speaker: label, words: [word], overlap: overlap))
            }
        }

        // 2. Fold short islands A [B] A into A.
        var changed = true
        while changed {
            changed = false
            var i = 1
            while i < drafts.count - 1 {
                let island = drafts[i]
                let span = (island.endMS ?? 0) - (island.startMS ?? 0)
                if drafts[i - 1].speaker == drafts[i + 1].speaker,
                   island.speaker != drafts[i - 1].speaker,
                   island.words.count <= maxIslandWords, span < maxIslandMS {
                    drafts[i - 1].words += island.words + drafts[i + 1].words
                    drafts[i - 1].overlap = drafts[i - 1].overlap || island.overlap || drafts[i + 1].overlap
                    drafts.removeSubrange(i...(i + 1))
                    changed = true
                } else {
                    i += 1
                }
            }
        }

        // 3. Meeting IDs in order of first appearance.
        var ids: [String: SpeakerID] = [:]
        var order: [SpeakerID] = []
        let turns = drafts.map { draft -> Turn in
            var id: SpeakerID?
            if let label = draft.speaker {
                if ids[label] == nil {
                    let new = SpeakerID(rawValue: "voice-\(order.count + 1)")
                    ids[label] = new
                    order.append(new)
                }
                id = ids[label]
            }
            let disputed = draft.words.contains { disputedWordIDs.contains($0.id) }
            return Turn(id: "turn-\(draft.words[0].id)", startMS: draft.startMS, endMS: draft.endMS,
                        wordIDs: draft.words.map(\.id), text: join(draft.words),
                        speakerID: id, status: id == nil ? .unresolved : .resolved,
                        overlap: draft.overlap,
                        wordReviewReasons: disputed ? [.draftFinalDisagreement] : [],
                        speakerReviewReasons: draft.overlap ? [.overlap] : [])
        }
        return (turns, order)
    }

    private func distance(_ t: Int, _ seg: DiarizationSegment) -> Int {
        t < seg.startMS ? seg.startMS - t : (t >= seg.endMS ? t - seg.endMS : 0)
    }

    // Keep Hindi vowel marks and conjuncts joined, with no space before punctuation.
    private func join(_ words: [Word]) -> String {
        words.dropFirst().reduce(into: words.first?.text ?? "") { text, word in
            if let last = text.last, let first = word.text.first,
               !last.isWhitespace, !first.isWhitespace,
               !word.text.allSatisfy(\.isPunctuation),
               (String(last) + String(first)).count > 1 {
                text += " "
            }
            text += word.text
        }
    }
}
