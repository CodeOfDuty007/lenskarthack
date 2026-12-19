import Testing
@testable import SpeakerAttribution

struct CoverageTests {
    let word = TimedWord(id: 1, text: "हाँ", startMS: 0, endMS: 400)

    func split(_ boundary: Int) -> SpeakerTimeline {
        SpeakerTimeline([.init(1, 0, boundary), .init(2, boundary, 400)])
    }

    @Test func consecutiveActivity() {
        let clear = split(300).resolve(word)
        #expect(clear.decision == .assigned(1))
        #expect(clear.coverage(for: 1) == 0.75)
        #expect(clear.coverage(for: 2) == 0.25)
        #expect(!clear.overlap)
        let close = split(210).resolve(word)
        #expect(close.decision == .unresolved([.insufficientCoverage, .insufficientLead]))
        #expect(!close.overlap)
    }

    @Test func inclusiveAndIndependentThresholds() {
        #expect(split(240).resolve(word).decision == .assigned(1))
        let lead = CoverageThresholds(minCoverage: 0.5, minLead: 0.2)
        #expect(split(239).resolve(word, thresholds: lead).decision == .unresolved([.insufficientLead]))
        let coverage = CoverageThresholds(minCoverage: 0.6, minLead: 0.1)
        #expect(split(239).resolve(word, thresholds: coverage).decision == .unresolved([.insufficientCoverage]))
        #expect(split(210).resolve(word, thresholds: .init(minCoverage: 0.525, minLead: 0.05)).decision == .assigned(1))
        #expect(split(300).resolve(word, thresholds: .init(minLead: .nan)).decision == .unresolved([.invalidThresholds]))
    }

    @Test func tieAndSilenceCannotBeTunedAway() {
        let zero = CoverageThresholds(minCoverage: 0, minLead: 0)
        #expect(split(200).resolve(word, thresholds: zero).decision == .unresolved([.tie]))
        #expect(SpeakerTimeline([]).resolve(word, thresholds: zero).decision == .unresolved([.noActivity]))
    }

    @Test func unionAndClipping() {
        let input: [SpeakerInterval] = [
            .init(2, 300, 500), .init(1, 150, 200), .init(1, 0, 100), .init(1, 0, 100),
            .init(1, 50, 150), .init(1, 80, 90), .init(1, 250, 275)
        ]
        let timeline = SpeakerTimeline(input)
        #expect(timeline.original == input)
        #expect(timeline.activity[1] == [0..<200, 250..<275])
        #expect(timeline.resolve(word).coveredMS == [1: 225, 2: 100])
        #expect(timeline.resolve(word).decision == .unresolved([.insufficientCoverage]))
        #expect(timeline.simultaneous.isEmpty)
    }

    @Test func evenOneMillisecondOfSimultaneousSpeechBlocksAssignment() {
        let timeline = SpeakerTimeline([.init(1, 0, 401), .init(2, 399, 450), .init(3, 400, 480)])
        #expect(timeline.simultaneous == [399..<450])
        #expect(timeline.resolve(word).overlap)
        #expect(timeline.resolve(word).decision == .unresolved([.simultaneousSpeech]))
        #expect(timeline.resolve(.init(id: 2, text: "yes", startMS: 0, endMS: 399)).decision == .assigned(1))
    }

    @Test func timingLimitations() {
        let timeline = split(300)
        for start in [-1, 400, 401] {
            let invalid = TimedWord(id: 2, text: "no", startMS: start, endMS: 400)
            #expect(timeline.resolve(invalid).decision == .unresolved([.invalidTiming]))
        }
        let missing = TimedWord(id: 3, text: "no", startMS: nil, endMS: 400)
        #expect(timeline.resolve(missing).decision == .unresolved([.missingTiming]))
        var coarse = word
        coarse.segmentOnly = true
        #expect(timeline.resolve(coarse).decision == .unresolved([.segmentOnly]))
        #expect(timeline.resolve(coarse).coverage(for: 1) == nil)
        let bad = SpeakerTimeline([.init(1, 0, 400), .init(2, 20, 10)])
        #expect(bad.resolve(word).decision == .unresolved([.invalidActivity]))
    }
}
