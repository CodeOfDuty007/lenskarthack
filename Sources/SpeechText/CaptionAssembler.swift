import MeetingContract

extension RecognizedToken {
    var interval: Range<Int>? {
        guard timing != .unknown, let startMS, let endMS,
              startMS >= 0, startMS < endMS else { return nil }
        return startMS..<endMS
    }
}

/// The committed prefix is immutable. Unconfirmed evidence stays in the
/// ordered draft across omissions, including empty recognizer responses.
struct CaptionAssembler: Sendable {
    private(set) var sequence: Int?
    private var units: [CaptionUnit] = []
    private var trailingPunctuation: [RecognizedToken] = []
    private var committed = 0
    private var stableText = ""
    private var draftPrefix = ""
    private var draftPrefixEnd = 0
    private var stopped = false
    private var previousWindow: Range<Int>?

    var stable: [RecognizedToken] { units.prefix(committed).flatMap(\.pieces) }
    var draft: [RecognizedToken] { units.dropFirst(committed).flatMap(\.pieces) + trailingPunctuation }
    var words: [RecognizedToken] { units.flatMap(\.pieces) + trailingPunctuation }

    /// Read only the uncached tail. Punctuation can change without a lexical vote.
    var display: (stable: String, draft: String) {
        var text = draftPrefix
        let previous = stableText.last
        for unit in units[draftPrefixEnd...] {
            appendReading(unit.pieces, to: &text, after: previous)
        }
        appendReading(trailingPunctuation, to: &text, after: previous)
        return (stableText, text)
    }

    @discardableResult
    mutating func accept(sequence next: Int, window: Range<Int>, tokens: [RecognizedToken]) -> Bool {
        guard !stopped, window.lowerBound >= 0, !window.isEmpty,
              sequence.map({ next > $0 }) ?? true,
              previousWindow.map({ window.lowerBound >= $0.lowerBound }) ?? true
        else { return false }

        let visible = tokens.filter { $0.interval?.overlaps(window) ?? true }
        let incoming = CaptionUnit.hypothesis(visible, window: window, sequence: next)
        if incoming.isEmpty {
            // A punctuation-only update has no lexical vote. Repeated
            // updates replace that suffix without changing committed text.
            let suffix = visible.map(\.text).joined()
            if suffix.contains(where: { !$0.isWhitespace }) {
                let last = units.last?.pieces.map(\.text).joined() ?? ""
                trailingPunctuation = last.hasSuffix(suffix) ? [] : visible
            }
        } else if let previousWindow {
            trailingPunctuation = []
            merge(incoming, window: window, previous: previousWindow)
        } else {
            units = incoming
        }
        previousWindow = window
        sequence = next
        return true
    }

    /// Clip the search to the shared audio. A decoder can report a word or
    /// segment starting before the requested edge. Its center can extend the
    /// search left, without using duration as an identity test.
    private func overlap(_ incoming: [CaptionUnit], window: Range<Int>) -> Range<Int> {
        var left = window.lowerBound
        if let first = incoming.first?.interval, first.lowerBound < left {
            left = min(left, first.lowerBound + first.count / 2)
        }
        let right = window.upperBound
        var start = units.count
        while start > 0 {
            let unit = units[start - 1]
            guard (unit.interval ?? unit.window).upperBound > left else { break }
            start -= 1
        }
        // Once a known anchor is beyond this retry, preserve its entire
        // suffix, including any untimed fragments following the anchor.
        let end = units[start...].firstIndex { ($0.interval ?? $0.window).lowerBound >= right }
        return start..<(end ?? units.count)
    }

    private mutating func merge(_ incoming: [CaptionUnit], window: Range<Int>, previous: Range<Int>) {
        let range = overlap(incoming, window: window)
        // When the previous window included the committed edge but this
        // one starts beyond it, the match is a suffix, not a common prefix.
        // Keep that agreement pending until the new boundary is established.
        let crossedBoundary = committed > 0 && range.lowerBound == committed &&
            units[committed - 1].sequence == sequence
        // Keep slices temporary so replacing a rolling suffix can mutate
        // the backing array in place, even on long recordings.
        let sharedEnd = units[range].lazy.map(\.window.upperBound).max() ?? window.lowerBound
        let count = incoming.prefix { ($0.interval?.lowerBound ?? window.lowerBound) < sharedEnd }.count
        let steps = CaptionAlignment.steps(units[range], Array(incoming.prefix(count)),
                                           sliding: window.lowerBound > previous.lowerBound,
                                           extending: window.upperBound > previous.upperBound)
        var i = range.lowerBound, j = 0
        var merged: [CaptionUnit] = []
        for step in steps {
            switch step {
            case .retain:
                merged.append(units[i])
                i += 1
            case .insert:
                if i >= committed { merged.append(incoming[j]) }
                j += 1
            case .match, .substitute:
                if i < committed {
                    var fixed = units[i]
                    if step == .match {
                        fixed.window = window
                        fixed.interval = incoming[j].interval
                        fixed.sequence = incoming[j].sequence
                    }
                    merged.append(fixed)
                } else {
                    var current = incoming[j]
                    current.confirmed = step == .match && (units[i].confirmed || units[i].sequence == sequence)
                    merged.append(current)
                }
                i += 1
                j += 1
            }
        }
        if i >= committed { merged.append(contentsOf: incoming.dropFirst(j)) }
        units.replaceSubrange(range, with: merged)
        let former = committed
        if !crossedBoundary {
            while committed < units.count && units[committed].confirmed { committed += 1 }
        }
        updateDisplayPrefix(previouslyCommitted: former, unchangedUntil: range.lowerBound)
    }

    /// Committed pieces never change, even when their alignment bounds move.
    /// A missed confirmation can keep most of a long meeting in the draft.
    /// Cache only the draft before the current overlap, and rebuild it if a
    /// clipped retry reaches further back or if the stable boundary changed.
    private mutating func updateDisplayPrefix(previouslyCommitted: Int, unchangedUntil: Int) {
        for unit in units[previouslyCommitted..<committed] {
            appendReading(unit.pieces, to: &stableText)
        }
        let end = max(committed, unchangedUntil)
        if previouslyCommitted != committed || end < draftPrefixEnd {
            draftPrefix = ""
            draftPrefixEnd = committed
        }
        let previous = stableText.last
        for unit in units[draftPrefixEnd..<end] {
            appendReading(unit.pieces, to: &draftPrefix, after: previous)
        }
        draftPrefixEnd = end
    }

    mutating func stop() { stopped = true }
}

/// Preserve supplied separators. Insert a space between bare words, including
/// across the stable/draft boundary, so the display can concatenate both parts.
func reading(_ tokens: [RecognizedToken], after previous: Character? = nil) -> String {
    var result = ""
    appendReading(tokens, to: &result, after: previous)
    return result
}

private func appendReading(_ tokens: [RecognizedToken], to result: inout String, after previous: Character? = nil) {
    for token in tokens {
        guard let first = token.text.first else { continue }
        if let last = result.last ?? previous, !last.isWhitespace, !first.isWhitespace,
           !".,!?;:।॥)]}".contains(first), !"([{".contains(last) {
            result.append(" ")
        }
        result.append(token.text)
    }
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

        let text = captions.display
        return LiveSnapshot(meetingID: meetingID, sequence: sequence, elapsedMS: elapsedMS, micLevel: micLevel,
                            stableText: text.stable, draftText: text.draft)
    }

    /// Call at Stop before draining audio. The last accepted draft remains readable.
    public mutating func freeze() { captions.stop() }
}
