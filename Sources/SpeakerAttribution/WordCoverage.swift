/// Internal input for the contract adapter. Segment offsets bound the segment
/// only. Missing edges are never interpolated from neighbours.
struct TimedWord: Equatable {
    let id: Int
    let text: String
    let startMS: Int?
    let endMS: Int?
    var segmentOnly = false
    var uncertainText = false
    var separatorBefore = " "
    var startsTurn = false

    var span: Range<Int>? {
        guard let startMS, let endMS, startMS >= 0, endMS > startMS else { return nil }
        return startMS..<endMS
    }
}

/// Trial cutoffs on duration fractions, never confidence estimates.
public struct CoverageThresholds: Sendable, Equatable {
    public let minCoverage: Double
    public let minLead: Double
    /// Supply the measured minimum to flag short solo runs and gate transfers.
    /// Nil skips the solo recheck and uses 400 ms for identity reconciliation
    /// and short words with conflicting voices. No embedding model runs here.
    public let voiceCheckMinimumMS: Int?

    /// Use the measured minimum for the exact embedding model and runtime.
    /// Reject invalid calibration without silently restoring the trial value.
    public func withMeasuredVoiceMinimum(ms: Int) -> Self? {
        guard ms > 0 else { return nil }
        return Self(minCoverage: minCoverage, minLead: minLead, voiceCheckMinimumMS: ms)
    }

    public var effectiveVoiceMinimumMS: Int { voiceCheckMinimumMS ?? 400 }

    public init(minCoverage: Double = 0.60, minLead: Double = 0.20, voiceCheckMinimumMS: Int? = nil) {
        self.minCoverage = minCoverage
        self.minLead = minLead
        self.voiceCheckMinimumMS = voiceCheckMinimumMS
    }
}

struct WordEvidence: Equatable {
    enum Issue: Hashable {
        case missingTiming, invalidTiming, segmentOnly, invalidActivity
        case noActivity, simultaneousSpeech, tie, insufficientCoverage, insufficientLead
        case invalidThresholds, shortSpeakerSwitch
        case identityReview(IdentityMatch.Issue)
    }

    enum Decision: Equatable {
        case assigned(Int)
        case unresolved(Set<Issue>)

        var label: Int? {
            if case .assigned(let label) = self { return label }
            return nil
        }
    }

    let word: TimedWord
    let coveredMS: [Int: Int]
    let overlap: Bool
    let decision: Decision

    func coverage(for label: Int) -> Double? {
        guard !word.segmentOnly, let span = word.span else { return nil }
        return Double(coveredMS[label, default: 0]) / Double(span.count)
    }
}

extension SpeakerTimeline {
    func resolve(_ word: TimedWord, thresholds: CoverageThresholds = .init()) -> WordEvidence {
        var issues = Set<WordEvidence.Issue>()
        if word.segmentOnly { issues.insert(.segmentOnly) }
        if hasInvalidActivity { issues.insert(.invalidActivity) }
        if !(0...1).contains(thresholds.minCoverage) || !(0...1).contains(thresholds.minLead)
            || (thresholds.voiceCheckMinimumMS ?? 1) <= 0 {
            issues.insert(.invalidThresholds)
        }
        guard let span = word.span else {
            issues.insert(word.startMS == nil || word.endMS == nil ? .missingTiming : .invalidTiming)
            return WordEvidence(word: word, coveredMS: [:], overlap: false, decision: .unresolved(issues))
        }

        let overlap = !simultaneous.intersections(with: span).isEmpty
        if overlap { issues.insert(.simultaneousSpeech) }
        guard !word.segmentOnly else {
            return WordEvidence(word: word, coveredMS: [:], overlap: overlap, decision: .unresolved(issues))
        }

        let measured = activity.mapValues { $0.coveredMS(in: span) }
        guard let best = measured.max(by: { $0.value < $1.value }), best.value > 0 else {
            issues.insert(.noActivity)
            return WordEvidence(word: word, coveredMS: measured, overlap: overlap, decision: .unresolved(issues))
        }
        let second = measured.filter { $0.key != best.key }.values.max() ?? 0
        if best.value == second { issues.insert(.tie) }
        if Double(best.value) / Double(span.count) < thresholds.minCoverage {
            issues.insert(.insufficientCoverage)
        }
        // Subtract integer durations first so 60/40 passes exactly at a 20-point lead.
        if Double(best.value - second) / Double(span.count) < thresholds.minLead {
            issues.insert(.insufficientLead)
        }
        // Two consecutive voices preclude a continuous solo sample.
        // Withhold before grouping so a neighbour cannot absorb this word.
        // Without a supplied model minimum use a conservative 400 ms cutoff
        // for competing voices only. Clean short replies remain eligible.
        if issues.isEmpty, second > 0, span.count < thresholds.effectiveVoiceMinimumMS {
            issues.insert(.shortSpeakerSwitch)
        }
        return WordEvidence(
            word: word, coveredMS: measured, overlap: overlap,
            decision: issues.isEmpty ? .assigned(best.key) : .unresolved(issues)
        )
    }
}
