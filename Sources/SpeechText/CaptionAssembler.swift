import MeetingContract

extension RecognizedToken {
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

        let incoming = tokens.filter { $0.interval?.overlaps(window) ?? true }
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
            let remainder = draft.dropFirst(prefixEnd)
            let tail = remainder.drop { ($0.interval?.lowerBound ?? previousWindow.lowerBound) < window.upperBound }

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

            // With no old clock, require an exact suffix/prefix match.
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

    private func overlapCount(_ old: ArraySlice<RecognizedToken>, _ new: [RecognizedToken]) -> Int {
        stride(from: min(old.count, new.count), through: 1, by: -1).first { count in
            old.suffix(count).elementsEqual(new.prefix(count)) { $0.text == $1.text }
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
