/// A worksheet row is one independently frozen human turn. Include every
/// visible fragment, nil for unclear speakers, and [] for a missing turn.
/// Person numbers are anonymous reference identifiers.
public struct ReferenceContribution<Label: Hashable & Sendable>: Sendable {
    public let person: Int
    public let fragmentLabels: [Label?]

    public init(_ person: Int, _ fragmentLabels: [Label?]) {
        self.person = person
        self.fragmentLabels = fragmentLabels
    }
}

public struct TurnRate: Sendable, Equatable {
    public let correct: Int
    public let total: Int

    public init(correct: Int, total: Int) {
        self.correct = correct
        self.total = total
    }

    // Preserve raw counts and compare fractions without rounding or overflow.
    func isBelow(_ other: TurnRate) -> Bool {
        let lhs = correct.multipliedFullWidth(by: other.total)
        let rhs = other.correct.multipliedFullWidth(by: total)
        return lhs.high == rhs.high ? lhs.low < rhs.low : lhs.high < rhs.high
    }
}

public struct TurnScore: Sendable {
    public enum Outcome: Sendable, Equatable {
        case correct, missing, unresolved, wrongLabel
    }

    public let outcomes: [Outcome]
    public let perSpeaker: [Int: TurnRate]
    public let overall: TurnRate
    public var lowestIndividual: TurnRate? {
        perSpeaker.keys.sorted().compactMap { perSpeaker[$0] }.min { $0.isBelow($1) }
    }

    /// Only the two rate criteria. Speaker count, established identity swaps
    /// and meeting qualification must be checked independently.
    public var meetsRateThresholds: Bool {
        guard let lowestIndividual else { return false }
        return !overall.isBelow(TurnRate(correct: 95, total: 100))
            && !lowestIndividual.isBelow(TurnRate(correct: 90, total: 100))
    }
}

public struct TurnScorer<Label: Hashable & Sendable>: Sendable {
    public let personForLabel: [Label: Int]

    /// Supply only clear introductions or opening evidence, in order.
    /// First established bindings stand even if a split or swap follows.
    public init(openings: [(label: Label, person: Int)]) {
        var mapping: [Label: Int] = [:]
        var people = Set<Int>()
        for (label, person) in openings where mapping[label] == nil {
            if people.insert(person).inserted { mapping[label] = person }
        }
        personForLabel = mapping
    }

    public func score(_ reference: [ReferenceContribution<Label>]) -> TurnScore {
        var counts: [Int: TurnRate] = [:]
        var outcomes: [TurnScore.Outcome] = []
        var correct = 0
        for turn in reference {
            let outcome = evaluate(turn)
            outcomes.append(outcome)
            let previous = counts[turn.person] ?? TurnRate(correct: 0, total: 0)
            let credit = outcome == .correct ? 1 : 0
            counts[turn.person] = TurnRate(correct: previous.correct + credit, total: previous.total + 1)
            correct += credit
        }
        return TurnScore(
            outcomes: outcomes, perSpeaker: counts,
            overall: TurnRate(correct: correct, total: reference.count)
        )
    }

    private func evaluate(_ turn: ReferenceContribution<Label>) -> TurnScore.Outcome {
        if turn.fragmentLabels.isEmpty { return .missing }
        if turn.fragmentLabels.contains(nil) { return .unresolved }
        for case let label? in turn.fragmentLabels where personForLabel[label] != turn.person {
            return .wrongLabel
        }
        return .correct
    }
}
