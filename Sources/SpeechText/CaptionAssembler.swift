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
    private var heldLastReading = false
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
        if !heldLastReading, !units.isEmpty, let previousWindow, window.upperBound > previousWindow.upperBound,
           previousWindow.upperBound - window.lowerBound >= 2_000,
           window.count <= 8_000, repeatedTail(incoming) {
            // Keep one clock update, but do not add a second lexical vote.
            // Always consider the following window, even on fast speech.
            heldLastReading = true
            self.previousWindow = window
            sequence = next
            return true
        }
        heldLastReading = false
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

    /// A very dense eight-second preview with coarse timing can restart
    /// a whole earlier phrase. Only hold an exact, varied eight-word tail.
    /// Short repetitions and precisely timed speech keep every occurrence.
    private func repeatedTail(_ incoming: [CaptionUnit]) -> Bool {
        guard incoming.count >= 32,
              incoming.lazy.filter({ $0.pieces.first?.timing == .segment }).prefix(4).count == 4
        else { return false }
        let words = incoming.suffix(8).map(\.key)
        guard Set(words).count >= 5 else { return false }
        for start in 0...(incoming.count-16) where incoming[start].key == words[0] {
            if words.indices.allSatisfy({ incoming[start+$0].key == words[$0] }) { return true }
        }
        return false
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
        // A decoder can time the first words across a quiet lead-in.
        // When that edge slides, exact repeated words just outside the
        // inferred overlap may still belong to the same spoken phrase.
        // Require a time match inside a multi-word anchor, and bound the
        // search independently of the length of the meeting.
        if let previousWindow, previousWindow.lowerBound < window.lowerBound,
           window.upperBound > previousWindow.upperBound,
           previousWindow.upperBound - window.lowerBound >= 2_000, incoming.count >= 3, start > 0 {
            let bound = max(0, start - 12)
            var best = 0, closest = start
            for index in (bound..<start).reversed() {
                guard units[index].window.upperBound > window.lowerBound else { break }
                guard units[index].key == incoming[0].key else { continue }
                var n = 0, anchored = false, varied = false
                while n < incoming.count && index + n < units.count && n < 16 {
                    let older = units[index + n], newer = incoming[n]
                    if older.key != newer.key || older.window.upperBound <= window.lowerBound { break }
                    if let a = older.interval, let b = newer.interval,
                        a.overlaps(b) { anchored = true }
                    if older.key != incoming[0].key { varied = true }
                    n += 1
                }
                if n >= 3 && anchored && varied && index + n >= start && n > best {
                    closest = index
                    best = n
                }
            }
            start = closest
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
        var count = incoming.prefix { ($0.interval?.lowerBound ?? window.lowerBound) < sharedEnd }.count
        // Tokens can start just beyond the earlier window's reported end.
        // Let the alignment see a matching suffix if a shared phrase runs
        // over that edge. Two distinct occurrences separated by a clear
        // interval must remain distinct.
        if count > 0, count < incoming.count, range.count >= 2,
           window.upperBound > previous.upperBound, previous.upperBound - window.lowerBound >= 2_000 {
            let last = range.upperBound - 1
            for extra in 1...min(3, incoming.count-count, range.count-1) {
                let a = last-extra, b = count-1
                guard a >= committed - 1, units[a].key != units[last].key,
                      units[a].key == incoming[b].key, let left = units[a].interval,
                      let right = incoming[b].interval, left.overlaps(right),
                      let before = units[last].interval, sharedEnd - before.upperBound <= 240,
                      let after = incoming[b+extra].interval, after.lowerBound - sharedEnd <= 220,
                      (1...extra).allSatisfy({ units[a+$0].key == incoming[b+$0].key }) else { continue }
                count += extra
                break
            }
        }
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
