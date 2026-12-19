import MeetingContract

extension RecognizedToken {
    /// Match case and incidental punctuation only. Never render this key.
    fileprivate var captionKey: String {
        let words = lexicalWords(text)
        return words.isEmpty ? text : words.joined(separator: " ")
    }

    fileprivate func sameOccurrence(as other: Self) -> Bool {
        guard let a = interval, let b = other.interval, captionKey == other.captionKey else { return false }
        let overlap = min(a.upperBound, b.upperBound) - max(a.lowerBound, b.lowerBound)
        return overlap > max(a.count, b.count) / 2
    }

    var interval: Range<Int>? {
        guard timing != .unknown, let startMS, let endMS,
              startMS >= 0, startMS < endMS else { return nil }
        return startMS..<endMS
    }
}

/// One instance per capture. The session routes results by meeting ID and
/// assigns sequence numbers when scheduling recognition, before decoding.
struct CaptionAssembler: Sendable {
    private(set) var sequence: Int?
    private(set) var stable: [RecognizedToken] = []
    private(set) var draft: [RecognizedToken] = []
    private var stopped = false
    private var previousWindow: Range<Int>?

    /// Replace the whole display with these words on each accepted update.
    var words: [RecognizedToken] { stable + draft }

    /// A rolling window is a complete reading of [start, end) on the original
    /// clock. The left edge advances the stable prefix. A shorter retry can
    /// revise the middle without discarding a previously observed tail.
    @discardableResult
    mutating func accept(sequence next: Int, window: Range<Int>, tokens: [RecognizedToken]) -> Bool {
        guard !stopped, window.lowerBound >= 0, !window.isEmpty,
              sequence.map({ next > $0 }) ?? true,
              previousWindow.map({ window.lowerBound >= $0.lowerBound }) ?? true
        else { return false }

        var incoming = tokens.filter { $0.interval?.overlaps(window) ?? true }
        if let previousWindow {
            let left = window.lowerBound
            // Only words entirely before the window can become stable.
            var prefixEnd = 0
            for (index, token) in draft.enumerated() {
                guard let span = token.interval else {
                    if previousWindow.upperBound <= left { prefixEnd = index + 1 }
                    continue
                }
                guard span.upperBound <= left else { break }
                // Keep untimed fragments preceding this anchor in source order.
                prefixEnd = index + 1
            }
            stable.append(contentsOf: draft.prefix(prefixEnd))
            // A small shift of the end offset can bring a stable word back
            // into the new window. Keep stable text immutable.
            if let last = stable.last, last.timing == .word,
               let first = incoming.first, first.timing == .word,
               last.sameOccurrence(as: first) {
                incoming.removeFirst()
            }
            let remainder = draft.dropFirst(prefixEnd)
            restoreUntimedRuns(from: remainder, in: &incoming)
            // A short retry must cover a majority of a word before its
            // absence can remove that word from the right edge.
            let tail = remainder.drop { old in
                guard let span = old.interval else { return true }
                guard span.lowerBound < window.upperBound else { return false }
                if span.upperBound <= window.upperBound { return true }
                let covered = window.upperBound - max(span.lowerBound, left)
                return covered > span.count / 2 || incoming.contains {
                    $0.sameOccurrence(as: old)
                }
            }

            // A word across the edge may reappear on a retry of this window.
            // Keep it replaceable until the window advances past its end.
            let boundary = remainder.prefix { token in
                guard let span = token.interval else { return false }
                return span.lowerBound < left
            }
            var retained = boundary.prefix { ($0.endMS ?? left) <= (incoming.first?.interval?.lowerBound ?? left) }

            // A coarse segment can straddle the edge with only its last
            // few words repeated. Keep the prefix without dividing its time.
            if !boundary.isEmpty, boundary.allSatisfy({ $0.timing == .segment }),
               let first = incoming.first?.interval, boundary.last?.interval?.overlaps(first) == true {
                let count = overlapCount(boundary, incoming)
                if count > 0 { retained = boundary.dropLast(count) }
            }

            // With no old clock, require a normalized suffix/prefix match.
            if previousWindow.lowerBound < left, previousWindow.overlaps(window),
               remainder.allSatisfy({ $0.interval == nil }) {
                stable.append(contentsOf: remainder.dropLast(overlapCount(remainder, incoming)))
            }
            draft = Array(retained) + incoming + Array(tail)
        } else {
            draft = incoming
        }
        previousWindow = window
        sequence = next
        return true
    }

    // An untimed run belongs before its next source anchor. A refresh
    // that repeats the anchor alone cannot establish that the run was
    // absent. Carry it forward without assigning it the anchor's time.
    private func restoreUntimedRuns(from remainder: ArraySlice<RecognizedToken>,
                                    in incoming: inout [RecognizedToken]) {
        var cursor = incoming.startIndex
        var pending: [RecognizedToken] = []
        for token in remainder {
            guard token.interval != nil else {
                pending.append(token)
                continue
            }
            defer { pending.removeAll(keepingCapacity: true) }
            guard !pending.isEmpty,
                  let index = incoming[cursor...].firstIndex(where: {
                      $0.sameOccurrence(as: token)
                  }) else { continue }
            if index == 0 || incoming[index - 1].interval != nil {
                incoming.insert(contentsOf: pending, at: index)
                cursor = index + pending.count + 1
            } else {
                cursor = index + 1
            }
        }
    }

    private func overlapCount(_ old: ArraySlice<RecognizedToken>, _ new: [RecognizedToken]) -> Int {
        stride(from: min(old.count, new.count), through: 1, by: -1).first { count in
            old.suffix(count).elementsEqual(new.prefix(count)) { $0.captionKey == $1.captionKey }
        } ?? 0
    }

    /// Freeze previews while the session drains accepted audio.
    mutating func stop() { stopped = true }
}

/// Preserve supplied separators. Insert a space between bare words, including
/// across the stable/draft boundary, so the display can concatenate both parts.
func reading(_ tokens: [RecognizedToken], after previous: Character? = nil) -> String {
    var result = ""
    for token in tokens {
        guard let first = token.text.first else { continue }
        if let last = result.last ?? previous, !last.isWhitespace, !first.isWhitespace,
           !".,!?;:।॥)]}".contains(first), !"([{".contains(last) {
            result.append(" ")
        }
        result.append(token.text)
    }
    return result
}

/// One rolling caption stream per meeting. Assign sequence numbers when
/// scheduling recognition and supply token offsets relative to capture start.
public struct LiveCaptionBuilder: Sendable {
    private let meetingID: MeetingID
    private var captions = CaptionAssembler()

    public init(meetingID: MeetingID) {
        self.meetingID = meetingID
    }

    /// Complete accepted preview, including the stable prefix. Pass this once
    /// as `drafts` to FinalTextBuilder, even if some preview jobs were skipped.
    public var draftTokens: [RecognizedToken] { captions.words }

    /// Replace the entire display with `stableText + draftText`. Each window
    /// supplies a complete reading of [windowStartMS, windowEndMS). Returns nil
    /// for invalid windows, regressing starts, stale sequences or after freeze.
    public mutating func ingest(sequence: Int, windowStartMS: Int, windowEndMS: Int,
                                tokens: [RecognizedToken], elapsedMS: Int, micLevel: Double) -> LiveSnapshot? {
        guard windowStartMS < windowEndMS,
              captions.accept(sequence: sequence, window: windowStartMS..<windowEndMS, tokens: tokens)
        else { return nil }

        let stable = reading(captions.stable)
        return LiveSnapshot(meetingID: meetingID, sequence: sequence, elapsedMS: elapsedMS, micLevel: micLevel,
                            stableText: stable, draftText: reading(captions.draft, after: stable.last))
    }

    /// Call at Stop before draining audio. The last accepted draft remains readable.
    public mutating func freeze() { captions.stop() }
}
