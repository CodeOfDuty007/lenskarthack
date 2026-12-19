import Testing
@testable import SpeakerAttribution

struct FragmentTests {
    @Test(arguments: ["nahi", "haan", "yes", "Monday", "नहीं"])
    func quietOneWordReply(_ reply: String) {
        let timeline = SpeakerTimeline([.init(1, 0, 940), .init(2, 940, 1000), .init(1, 1000, 3000)])
        let result = timeline.fragments([
            .init(id: 10, text: "send", startMS: 0, endMS: 940),
            .init(id: 11, text: reply, startMS: 940, endMS: 1000),
            .init(id: 12, text: "today?", startMS: 1000, endMS: 3000)
        ])
        #expect(result.map(\.text) == ["send", reply, "today?"])
        #expect(result.map(\.decision.label) == [1, 2, 1])
        #expect(result.map(\.id) == [10, 11, 12])
    }

    @Test func interruptionAndRestatement() {
        let timeline = SpeakerTimeline([.init(1, 0, 1000), .init(2, 410, 450)])
        let result = timeline.fragments([
            .init(id: 1, text: "Friday", startMS: 0, endMS: 300),
            .init(id: 2, text: "nahi", startMS: 300, endMS: 500),
            .init(id: 3, text: "yes?", startMS: 410, endMS: 450),
            .init(id: 4, text: "Monday", startMS: 500, endMS: 800, uncertainText: true),
            .init(id: 5, text: "तक", startMS: 800, endMS: 950),
            .init(id: 6, text: "।", startMS: 950, endMS: 1000, separatorBefore: "")
        ])
        #expect(result.map(\.decision.label) == [1, nil, nil, 1])
        #expect(result.map(\.overlap) == [false, true, true, false])
        #expect(result.map(\.uncertainText) == [false, false, false, true])
        #expect(result.map(\.text) == ["Friday", "nahi", "yes?", "Monday तक।"])
        #expect(result[1].decision == .unresolved([.simultaneousSpeech]))
        #expect(result[3].span == 500..<1000)
        #expect(result[3].words.map(\.word.id) == [4, 5, 6])
    }

    @Test func stableOrderingAndUntimedSlots() {
        let timeline = SpeakerTimeline([.init(1, 0, 500)])
        let input = [
            TimedWord(id: 9, text: "c", startMS: 300, endMS: 400),
            .init(id: 3, text: "?", startMS: nil, endMS: nil),
            .init(id: 7, text: "a", startMS: 100, endMS: 200),
            .init(id: 2, text: "b", startMS: 100, endMS: 200, segmentOnly: true)
        ]
        let result = timeline.fragments(input)
        #expect(result.map(\.id) == [7, 3, 2, 9])
        #expect(result[1].span == nil)
        #expect(result[1].decision == .unresolved([.missingTiming]))
        #expect(result[2].decision == .unresolved([.segmentOnly]))
        #expect(!result[2].overlap)
        #expect(result == timeline.fragments(input))
        #expect(timeline.fragments([]).isEmpty)
    }

    @Test func returningVoiceAndExplicitBoundary() {
        let timeline = SpeakerTimeline([.init(1, 0, 200), .init(2, 200, 500), .init(1, 500, 900)])
        let result = timeline.fragments([
            .init(id: 1, text: "first", startMS: 0, endMS: 200),
            .init(id: 2, text: "next", startMS: 500, endMS: 700),
            .init(id: 3, text: "last", startMS: 700, endMS: 900, startsTurn: true)
        ])
        #expect(result.map(\.id) == [1, 2, 3])
        #expect(result.map(\.decision.label) == [1, 1, 1])
    }

    @Test func voiceEvidenceStopsAtOtherSpeechAndSilence() throws {
        let timeline = SpeakerTimeline([
            .init(1, 0, 700), .init(1, 700, 1200), .init(1, 1201, 2500),
            .init(2, 200, 400), .init(3, 900, 1000)
        ])
        let word = TimedWord(id: 1, text: "हाँ", startMS: 410, endMS: 480)
        let short = try #require(timeline.fragments([word]).first)
        #expect(timeline.voiceRecheck(short, minimumMS: 70) == .direct(410..<480))
        #expect(timeline.voiceRecheck(short, minimumMS: 500) == .extended(400..<900))
        #expect(timeline.voiceRecheck(short, minimumMS: 501) == .ineligible(.tooShort))
        #expect(timeline.voiceRecheck(short, minimumMS: 0) == .ineligible(.invalidMinimum))
        let edge = timeline.fragments([.init(id: 2, text: "yes", startMS: 1100, endMS: 1200)])[0]
        #expect(timeline.voiceRecheck(edge, minimumMS: 200) == .extended(1000..<1200))
        #expect(timeline.voiceRecheck(edge, minimumMS: 201) == .ineligible(.tooShort))
    }

    @Test func assignedIsNotNecessarilyClean() {
        let timeline = SpeakerTimeline([.init(1, 0, 300), .init(2, 300, 400)])
        let result = timeline.fragments([
            .init(id: 1, text: "no", startMS: 0, endMS: 400),
            .init(id: 2, text: "?", startMS: 250, endMS: 350)
        ])
        #expect(result[0].decision == .assigned(1))
        #expect(timeline.voiceRecheck(result[0], minimumMS: 100) == .ineligible(.lacksContinuousEvidence))
        #expect(timeline.voiceRecheck(result[1], minimumMS: 100) == .ineligible(.unresolved))
    }
}
