import MeetingContract

/// Diarizer-first attribution. Every word gets the speaker whose segments
/// overlap it most. Untimed words generally follow the previous word, with
/// a narrow exception for the opening of a new sentence. A distinct
/// punctuated reply survives smoothing. Overlap is a flag, never a split.
public struct SimpleAttributor: Sendable {
    public var maxIslandWords: Int
    public var maxIslandMS: Int

    public init(maxIslandWords: Int = 2, maxIslandMS: Int = 1_000) {
        self.maxIslandWords = maxIslandWords
        self.maxIslandMS = maxIslandMS
    }

    private struct Assignment {
        let word: Word
        var speaker: String?
        let overlap: Bool
        let inGap: Bool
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
        var assignments: [Assignment] = []
        assignments.reserveCapacity(ordered.count)
        // A leading untimed word has no predecessor. Seed it from the first
        // segment so only an empty diarization leaves words unresolved.
        var previous = segs.first?.localSpeaker
        // Native segments normally arrive in start order. Preserve the original
        // order on other inputs, including how ties are settled. Only timed
        // words advance the cursor, and Word.ordered sorts those by start.
        let chronological = zip(segs,segs.dropFirst()).allSatisfy { $0.startMS <= $1.startMS }
        var first = 0
        var nearestLeft: DiarizationSegment?
        for word in ordered {
            var label = previous
            var overlap = false
            var inGap = false
            if let s = word.startMS, let e = word.endMS, e > s, !segs.isEmpty {
                var covered: [String: Int] = [:]
                var labels: [String] = []
                if chronological {
                    while first < segs.count && segs[first].endMS <= s {
                        let done = segs[first]
                        // Nested speech may end earlier than a preceding span.
                        // A tie still belongs to the earlier segment.
                        if done.endMS > (nearestLeft?.endMS ?? Int.min) { nearestLeft = done }
                        first += 1
                    }
                }
                for seg in segs[first...] {
                    if chronological && seg.startMS >= e { break }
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
                    inGap = true
                    let mid = s + (e - s) / 2
                    if chronological {
                        // With no overlap, the first remaining segment is the
                        // nearest one to the right. Prefer the left on a tie.
                        let right = first < segs.count ? segs[first] : nil
                        if let left = nearestLeft, let right {
                            label = (distance(mid,left) <= distance(mid,right) ? left : right).localSpeaker
                        } else {
                            label = (nearestLeft ?? right)?.localSpeaker
                        }
                    } else {
                        label = segs.min(by: { distance(mid, $0) < distance(mid, $1) })?.localSpeaker
                    }
                }
            }
            previous = label
            assignments.append(Assignment(word: word, speaker: label, overlap: overlap, inGap: inGap))
        }

        // Move the label only. Overlap and any review evidence follow each word.
        alignOpenings(&assignments, segments: segs)
        var drafts: [Draft] = []
        for item in assignments {
            let word = item.word, label = item.speaker, overlap = item.overlap
            if let last = drafts.indices.last, drafts[last].speaker == label {
                drafts[last].words.append(word)
                drafts[last].overlap = drafts[last].overlap || overlap
            } else {
                drafts.append(Draft(speaker: label, words: [word], overlap: overlap))
            }
        }

        // 2. Fold short islands A [B] A into A, preserving whole replies.
        var changed = true
        while changed {
            changed = false
            var i = 1
            while i < drafts.count - 1 {
                let island = drafts[i]
                let span = (island.endMS ?? 0) - (island.startMS ?? 0)
                if drafts[i - 1].speaker == drafts[i + 1].speaker,
                   island.speaker != drafts[i - 1].speaker,
                   !(endsSentence(drafts[i - 1].words.last) && endsSentence(island.words.last)),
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

        // 3. Use only an existing acoustic transition. No expected count,
        // alternating-speaker assumption or words from the draft are involved.
        tidyBoundaries(&drafts)

        // 4. Meeting IDs in order of first appearance.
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

    private func endsSentence(_ word: Word?) -> Bool {
        guard let text = word?.text, let end = text.last(where: { !"”’\"')]}".contains($0) && !$0.isWhitespace }) else {
            return false
        }
        return ".!?।॥。！？".contains(end)
    }

    /// Whisper can leave an opening phrase untimed, or give several words a
    /// single short span. When a measured speaker change falls in the middle
    /// of a sentence, keep that weakly timed opening with its continuation.
    private func alignOpenings(_ items: inout [Assignment], segments: [DiarizationSegment]) {
        for i in items.indices.dropFirst() where items[i].speaker != items[i-1].speaker {
            let anchor = items[i].word
            guard anchor.timingQuality != .unknown, let start = anchor.startMS,
                  let end = anchor.endMS, anchor.timingQuality == .word || end - start <= 400,
                  let initial = anchor.text.first, initial.isLetter, !initial.isUppercase,
                  !endsSentence(items[i-1].word) else { continue }

            // A few measured words can also land just before the switch.
            // Stop at a pause or full sentence. Do not cross multiple voices.
            var j = i
            while j > 0, i - j < 3, items[j-1].speaker == items[i-1].speaker,
                  items[j-1].word.timingQuality == .word, !endsSentence(items[j-1].word),
                  let end = items[j-1].word.endMS, let next = items[j].word.startMS,
                  abs(next - end) <= 220, let from = items[j-1].word.startMS,
                  start - from <= 600 { j -= 1 }

            guard j > 0, let next = items[j].word.startMS else { continue }
            var opening = j
            let fallback = items[j-1].word
            if fallback.timingQuality == .word || items[j-1].speaker != items[i-1].speaker {
                // A measured phrase needs independent ambiguity on every word.
                guard j < i, items[j..<i].allSatisfy({ $0.overlap || $0.inGap }) else { continue }
            } else {
                if fallback.timingQuality == .segment {
                    guard let from = fallback.startMS, let to = fallback.endMS,
                          to - from <= 400, abs(next - to) <= 220 else { continue }
                } else if fallback.startMS != nil || fallback.endMS != nil { continue }

                // Never divide a group that shares one coarse interval.
                while opening > 0, items[opening-1].speaker == items[i-1].speaker,
                      items[opening-1].word.timingQuality == fallback.timingQuality,
                      items[opening-1].word.startMS == fallback.startMS,
                      items[opening-1].word.endMS == fallback.endMS { opening -= 1 }
                if items[opening..<j].contains(where: { endsSentence($0.word) }) {
                    // A complete reply stays put. A shared span can also include
                    // two sentences when the decoder collapsed their timings.
                    guard fallback.timingQuality == .segment, j - opening >= 2,
                          !endsSentence(fallback) || (j < i && items[j..<i].allSatisfy(\.overlap))
                    else { continue }
                }
            }
            let from = items[opening].word.startMS ?? next
            guard opening > 0, i - opening <= 6,
                  let leading = items[opening].word.text.first, leading.isLetter, !leading.isLowercase,
                  endsSentence(items[opening-1].word),
                  let previousEnd = items[opening-1].word.endMS, previousEnd >= 0,
                  from - previousEnd >= 120,
                  segments.contains(where: {
                      $0.localSpeaker == items[i].speaker && $0.endMS > start &&
                      $0.startMS >= from - 1200 && $0.startMS - from <= 600
                  }) else { continue }
            for index in opening..<i { items[index].speaker = items[i].speaker }
        }
    }

    private func tidyBoundaries(_ turns: inout [Draft]) {
        guard turns.count > 1 else { return }
        for i in 1..<turns.count {
            let left = turns[i-1], right = turns[i]
            guard !left.overlap, !right.overlap,
                  !endsSentence(left.words.last),
                  let last = left.words.last, let first = right.words.first,
                  let end = last.endMS, let start = first.startMS,
                  abs(start - end) <= 220,
                  first.text.first?.isLowercase == true else { continue }

            // A tiny label occurring only at the edge, inside a continuous
            // sentence, is frequently just a clipped acoustic transient.
            if i == turns.count - 1, right.words.count == 1, left.words.count >= 4,
               let until = first.endMS, until > start, until - start <= 220,
               !turns[..<i].contains(where: { $0.speaker == right.speaker }),
               first.timingQuality == .word, start >= end - min(end, 40) {
                turns[i-1].words.append(first)
                turns.removeLast()
                return
            }

            // Allow up to three words of timestamp drift. Do not move a
            // full reply, cross silence, or trust segment-wide timestamps.
            let window = Array(left.words.suffix(4)) + Array(right.words.prefix(4))
            let split = min(4,left.words.count)
            var candidates: [(offset: Int, cost: Int)] = []
            for j in 1..<window.count where j != split && endsSentence(window[j-1]) {
                let shift = j - split
                guard abs(shift) <= 3, let initial = window[j].text.first, initial.isUppercase,
                      let previousEnd = window[j-1].endMS, let nextStart = window[j].startMS,
                      nextStart >= previousEnd - min(previousEnd, 80) else { continue }
                let moved = window[min(split,j)..<max(split,j)]
                guard !moved.dropLast().contains(where: { endsSentence($0) }),
                      moved.allSatisfy({ $0.timingQuality == .word }),
                      let from = moved.first?.startMS, let to = moved.last?.endMS,
                      to > from, to - from <= 1200,
                      zip(moved,moved.dropFirst()).allSatisfy({ pair in
                          guard let a = pair.0.endMS, let b = pair.1.startMS else { return false }
                          return abs(a-b) <= 220
                      }) else { continue }
                candidates.append((shift, to-from))
            }
            candidates.sort { $0.cost < $1.cost }
            guard let choice = candidates.first, candidates.count == 1 || candidates[1].cost - choice.cost > 150 else {
                continue
            }
            if choice.offset < 0 {
                turns[i].words.insert(contentsOf:left.words.suffix(-choice.offset), at:0)
                turns[i-1].words.removeLast(-choice.offset)
            } else {
                turns[i-1].words.append(contentsOf:right.words.prefix(choice.offset))
                turns[i].words.removeFirst(choice.offset)
            }
        }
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
