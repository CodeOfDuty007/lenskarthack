import Testing
@testable import SpeakerAttribution

struct ScoringTests {
    let scorer = TurnScorer(openings: [(10, 1), (20, 2), (30, 3)])

    @Test func quietSpeakerFailsDespiteOverallThreshold() {
        let reference = Array(repeating: ReferenceContribution(1, [10]), count: 8)
            + Array(repeating: ReferenceContribution(2, [20]), count: 7)
            + Array(repeating: ReferenceContribution(3, [30]), count: 4)
            + [.init(3, [nil])]
        let score = scorer.score(reference)
        #expect(score.overall == TurnRate(correct: 19, total: 20))
        #expect(score.perSpeaker[3] == TurnRate(correct: 4, total: 5))
        #expect(score.lowestIndividual == TurnRate(correct: 4, total: 5))
        #expect(!score.meetsRateThresholds)
    }

    @Test func exactBoundariesAndNoRounding() {
        let exact = Array(repeating: ReferenceContribution(1, [10]), count: 10)
            + Array(repeating: ReferenceContribution(2, [20]), count: 9)
            + [.init(2, [])]
        #expect(scorer.score(exact).meetsRateThresholds)
        let below = scorer.score(Array(exact.dropFirst()))
        #expect(below.lowestIndividual == TurnRate(correct: 9, total: 10))
        #expect(below.overall == TurnRate(correct: 18, total: 19))
        #expect(!below.meetsRateThresholds)
        let huge = TurnRate(correct: Int.max - 1, total: Int.max)
        #expect(huge.isBelow(TurnRate(correct: Int.max, total: Int.max)))
    }

    @Test func allFragmentsMustAgree() {
        let result = scorer.score([
            .init(1, [10, 10, 10]), .init(2, [20, 10, 20]),
            .init(1, [10, nil, 10]), .init(3, []), .init(3, [nil])
        ])
        #expect(result.outcomes == [.correct, .wrongLabel, .unresolved, .missing, .unresolved])
        #expect(result.overall == TurnRate(correct: 1, total: 5))
        #expect(result.perSpeaker[3] == TurnRate(correct: 0, total: 2))
    }

    @Test func swappedRemainderCannotRemap() {
        let result = scorer.score([
            .init(1, [10]), .init(2, [20]), .init(1, [20]), .init(2, [10]),
            .init(1, [20]), .init(2, [10]), .init(2, [20])
        ])
        #expect(result.overall == TurnRate(correct: 3, total: 7))
        #expect(result.outcomes.suffix(2) == [.wrongLabel, .correct])
    }

    @Test func splitsAndSharedLabelsGetNoExtraCredit() {
        let fixed = TurnScorer(openings: [(10, 1), (11, 1), (10, 2)])
        #expect(fixed.personForLabel == [10: 1])
        let score = fixed.score([.init(1, [10]), .init(1, [11]), .init(2, [10]), .init(3, [])])
        #expect(score.overall == TurnRate(correct: 1, total: 4))
        #expect(score.perSpeaker[2] == TurnRate(correct: 0, total: 1))
        #expect(score.perSpeaker[3] == TurnRate(correct: 0, total: 1))
    }

    @Test func noEvidenceCannotPass() {
        let empty = scorer.score([])
        #expect(empty.lowestIndividual == nil)
        #expect(!empty.meetsRateThresholds)
        #expect(TurnScorer(openings: []).score([.init(1, [1])]).outcomes == [.wrongLabel])
    }
}
