/// A fragment retains its individual source words and their evidence. A
/// resolved fragment never absorbs an unresolved word, even between two
/// identical labels. Surface unresolved decisions as “Speaker unclear”.
struct AttributionFragment: Equatable {
    private(set) var words: [WordEvidence]
    private(set) var span: Range<Int>?

    fileprivate init(_ first: WordEvidence) {
        words = [first]
        span = first.word.span
    }

    // Anchor the fragment to its first unique meeting-local word.
    var id: Int { words[0].word.id }
    var decision: WordEvidence.Decision { words[0].decision }
    var overlap: Bool { words[0].overlap }
    var uncertainText: Bool { words.contains { $0.word.uncertainText } }
    var text: String {
        words.dropFirst().reduce(into: words[0].word.text) { text, evidence in
            let word = evidence.word
            if let last = text.last, let first = word.text.first,
               !last.isWhitespace, !first.isWhitespace,
               !word.text.allSatisfy(\.isPunctuation),
               // Join split graphemes, including vowel marks and conjuncts,
               // without normalizing the recognizer's original scalars.
               (String(last) + String(first)).count > 1 {
                text += word.separatorBefore
            }
            text += word.text
        }
    }

    fileprivate mutating func appendIfContinuous(_ next: WordEvidence, on timeline: SpeakerTimeline) -> Bool {
        guard !next.word.startsTurn, let label = decision.label, next.decision == decision,
              let current = span, let incoming = next.word.span else { return false }
        if current.upperBound < incoming.lowerBound {
            let gap = current.upperBound..<incoming.lowerBound
            guard timeline.clean[label]?.coveredMS(in: gap) == gap.count else { return false }
        }
        words.append(next)
        span = current.lowerBound..<max(current.upperBound, incoming.upperBound)
        return true
    }
}

extension SpeakerTimeline {
    /// Input is in original emission order. Sort the known starts stably in
    /// their existing slots so untimed words retain their source positions.
    func fragments(_ input: [TimedWord], thresholds: CoverageThresholds = .init()) -> [AttributionFragment] {
        var ordered = input
        let slots = input.indices.filter { (input[$0].startMS ?? -1) >= 0 }
        let sorted = slots.sorted { lhs, rhs in
            let a = input[lhs].startMS!
            let b = input[rhs].startMS!
            return a == b ? lhs < rhs : a < b
        }
        for (slot, index) in zip(slots, sorted) { ordered[slot] = input[index] }

        var result: [AttributionFragment] = []
        for word in ordered {
            let evidence = resolve(word, thresholds: thresholds)
            if let last = result.indices.last, result[last].appendIfContinuous(evidence, on: self) {
                continue
            }
            result.append(AttributionFragment(evidence))
        }
        return result
    }
}

enum VoiceRecheck: Equatable {
    enum Blocker: Equatable {
        case invalidMinimum, unresolved, lacksContinuousEvidence, tooShort
    }

    case direct(Range<Int>)
    case extended(Range<Int>)
    case ineligible(Blocker)
}

extension SpeakerTimeline {
    /// The caller supplies the actual voice model's minimum. The sample must
    /// contain the whole fragment and stay within one uninterrupted solo run.
    func voiceRecheck(_ fragment: AttributionFragment, minimumMS: Int) -> VoiceRecheck {
        guard minimumMS > 0 else { return .ineligible(.invalidMinimum) }
        if case .unresolved(let issues) = fragment.decision, issues.contains(.shortSpeakerSwitch) {
            return .ineligible(.lacksContinuousEvidence)
        }
        guard let label = fragment.decision.label, let span = fragment.span else {
            return .ineligible(.unresolved)
        }
        guard !hasInvalidActivity,
              let solo = clean[label]?.intersections(with: span).first,
              solo.lowerBound <= span.lowerBound, solo.upperBound >= span.upperBound else {
            return .ineligible(.lacksContinuousEvidence)
        }
        if span.count >= minimumMS { return .direct(span) }
        guard solo.count >= minimumMS else { return .ineligible(.tooShort) }

        // Balance context, shifting towards the available side at a boundary.
        let ideal = span.lowerBound - (minimumMS - span.count) / 2
        let start = min(max(ideal, solo.lowerBound), solo.upperBound - minimumMS)
        return .extended(start..<(start + minimumMS))
    }
}
