import MeetingContract
import SpeakerAttribution
import Testing

struct SimpleAttributorTests {
    private let simple = SimpleAttributor()

    private func word(_ id: String, _ start: Int, _ end: Int) -> Word {
        Word(id: id, text: id, startMS: start, endMS: end, timingQuality: .word)
    }

    private func segment(_ speaker: String, _ start: Int, _ end: Int) -> DiarizationSegment {
        DiarizationSegment(localSpeaker: speaker, startMS: start, endMS: end)
    }

    @Test func pausesDoNotSplit() throws {
        let words = [word("a", 0, 200), word("b", 500, 900), word("c", 1050, 1100),
                     word("d", 1300, 1600), word("e", 2200, 2500)]
        let result = simple.attribute(words: words, segments: [
            segment("A", 0, 1000), segment("A", 1300, 2500)
        ])
        let turn = try #require(result.turns.first)
        #expect(result.turns.count == 1)
        #expect(turn.status == .resolved && turn.speakerID?.rawValue == "voice-1")
        #expect(turn.id == "turn-a" && turn.wordIDs == words.map(\.id))
        #expect(turn.startMS == 0 && turn.endMS == 2500)
    }

    @Test func realChangeSplits() {
        let result = simple.attribute(words: [word("a", 100, 200), word("b", 2500, 2600)],
                                      segments: [segment("A", 0, 2000), segment("B", 2100, 4000)])
        #expect(result.speakerIDs.map(\.rawValue) == ["voice-1", "voice-2"])
        #expect(result.turns.map(\.speakerID) == result.speakerIDs.map(Optional.some))
        #expect(result.turns.map(\.id) == ["turn-a", "turn-b"])
    }

    @Test func jitterBlipStaysInOneTurn() {
        let result = simple.attribute(words: [word("a", 0, 200), word("b", 1950, 2200), word("c", 3000, 3100)],
                                      segments: [segment("A", 0, 5000), segment("B", 2000, 2150)])
        #expect(result.turns.map(\.wordIDs) == [["a", "b", "c"]])
        #expect(result.turns.first?.overlap == true)
        #expect(result.speakerIDs.map(\.rawValue) == ["voice-1"])
    }

    @Test func smoothingFoldsGenuineOneWordReplyButKeepsThreeWords() {
        let segments = [segment("A", 0, 2000), segment("B", 2000, 2600), segment("A", 2700, 5000)]
        let before = word("question", 100, 900)
        let after = word("next", 2900, 3500)
        let short = [before, word("haan", 2000, 2600), after]
        let folded = simple.attribute(words: short, segments: segments, disputedWordIDs: ["haan"])
        #expect(folded.turns.map(\.text) == ["question haan next"])
        #expect(folded.turns.first?.wordReviewReasons == [.draftFinalDisagreement])
        #expect(folded.speakerIDs.map(\.rawValue) == ["voice-1"])
        let long = [before, word("haan", 2000, 2100), word("theek", 2100, 2400), word("hai", 2400, 2600), after]
        let kept = simple.attribute(words: long, segments: segments)
        #expect(kept.turns.map(\.text) == ["question", "haan theek hai", "next"])
        #expect(kept.turns.map { $0.speakerID?.rawValue } == ["voice-1", "voice-2", "voice-1"])
        #expect(SimpleAttributor(maxIslandMS: 400).attribute(words: short, segments: segments).turns.count == 3)
    }

    @Test func gapUsesNearestSegment() {
        let words = [word("one", 10, 100), word("two", 2050, 2090), word("three", 2600, 2800)]
        let result = simple.attribute(words: words, segments: [segment("A", 0, 2000), segment("B", 2500, 3000)])
        #expect(result.turns.map(\.wordIDs) == [["one", "two"], ["three"]])
    }

    @Test func orderedNestedSegmentsKeepNearestLeftAndOriginalTieOrder() {
        let attributor = SimpleAttributor(maxIslandWords:0)
        let words = [word("left",0,50),word("tie",680,720),word("right",840,900),
                     word("late",1200,1290)]
        // The smaller nested interval is not the closest to the gap. The
        // midpoint of "tie" is equidistant from A's end and B's start.
        let a = segment("A",0,600), nested = segment("C",110,180), b = segment("B",800,1050)
        let chronological = attributor.attribute(words:words,segments:[a,nested,b])
        #expect(chronological.turns.map(\.wordIDs) == [["left","tie"],["right","late"]])
        let reversed = attributor.attribute(words:words,segments:[b,nested,a])
        #expect(reversed.turns.map(\.wordIDs) == [["left"],["tie","right","late"]])
    }

    @Test func advancingWordsKeepEarlierOverlapsAndIgnoreUntimedSlots() {
        let input = [word("after",530,580), Word(id:"unknown",text:"now"),
                     word("before",0,30),word("middle",300,360),word("end",1100,1200)]
        let spans = [segment("A",0,480),segment("B",240,440),segment("B",250,480),
                     segment("C",480,980),segment("D",1010,1100),segment("D",1100,1200)]
        let result = SimpleAttributor(maxIslandWords:0).attribute(words:input,segments:spans)
        #expect(result.turns.map(\.wordIDs) == [["before","unknown"],["middle"],["after"],["end"]])
        #expect(result.turns.map(\.overlap) == [false,true,false,false])
    }

    @Test func untimedWordFollowsPrevious() {
        let words = [word("one", 0, 100), Word(id: "two", text: "two"), word("three", 400, 600)]
        let result = simple.attribute(words: words, segments: [segment("A", 0, 1000)])
        #expect(result.turns.map(\.wordIDs) == [["one", "two", "three"]])
        #expect(result.turns.first?.status == .resolved)
    }

    @Test func overlapKeepsResolvedSpeakerAndFlagsWholeTurn() throws {
        let words = [word("a", 0, 500), word("b", 1000, 2000)]
        let result = simple.attribute(words: words, segments: [segment("A", 0, 2000), segment("B", 1000, 2000)])
        let turn = try #require(result.turns.first)
        #expect(result.turns.count == 1)
        #expect(turn.overlap && turn.status == .resolved)
        #expect(turn.speakerID?.rawValue == "voice-1")
        #expect(turn.speakerReviewReasons == [.overlap])
    }

    @Test func noSegmentsProduceOneUnresolvedTurn() {
        let result = simple.attribute(words: [word("a", 0, 50), word("b", 200, 600)], segments: [])
        #expect(result.speakerIDs.isEmpty)
        #expect(result.turns.map(\.wordIDs) == [["a", "b"]])
        #expect(result.turns.first?.status == .unresolved)
        #expect(result.turns.first?.speakerID == nil)
        #expect(result.turns.first?.speakerReviewReasons == [.insufficientEvidence])
    }

    @Test func randomTimelinesCoverEachWordExactlyOnceBeforeContractFallback() {
        var state: UInt64 = 0x2026
        func draw(_ bound: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1
            return Int(state >> 32) % bound
        }
        for _ in 0..<200 {
            var words: [Word] = []
            for i in 0..<draw(40) {
                let start = draw(5000)
                words.append(draw(5) == 0 ? Word(id: String(i), text: "x")
                             : word(String(i), start, start + draw(500) + 1))
            }
            let segments = (0..<draw(16)).map { _ in
                let start = draw(5000)
                return segment(String(draw(4)), start, start + draw(1500) + 1)
            }
            let result = simple.attribute(words: words, segments: segments)
            #expect(result.turns.flatMap(\.wordIDs) == Word.ordered(words).map(\.id))
            #expect(result.turns.allSatisfy { ($0.speakerID == nil) == segments.isEmpty })
        }
    }

    @Test func mixedScriptSpacing() {
        let words = [word("Monday", 0, 300), word("तक", 300, 500), word("।", 500, 510)]
        let result = simple.attribute(words: words, segments: [segment("A", 0, 510)])
        #expect(result.turns.map(\.text) == ["Monday तक।"])
    }

    @Test func twoWordIslandUsesStrictDurationBoundary() {
        let segments = [segment("A", 0, 1000), segment("B", 1000, 2000), segment("A", 2000, 3000)]
        for end in [1999, 2000] {
            let words = [word("a", 0, 500), word("b", 1000, 1100), word("c", 1900, end), word("d", 2000, 2200)]
            let result = simple.attribute(words: words, segments: segments)
            #expect(result.turns.count == (end == 1999 ? 1 : 3))
            #expect(SimpleAttributor(maxIslandWords: 1).attribute(words: words, segments: segments).turns.count == 3)
        }
    }

    @Test func repeatedIslandsPreserveOverlapAndDisputes() {
        let words = (0..<5).map { word(String($0), $0 * 200, $0 * 200 + 100) }
        let segments = [segment("A", 0, 100), segment("B", 200, 300), segment("A", 400, 500),
                        segment("C", 600, 700), segment("D", 600, 650), segment("A", 800, 900)]
        let result = simple.attribute(words: words, segments: segments, disputedWordIDs: ["1"])
        #expect(result.turns.map(\.wordIDs) == [words.map(\.id)])
        #expect(result.turns.first?.speakerReviewReasons == [.overlap])
        #expect(result.turns.first?.wordReviewReasons == [.draftFinalDisagreement])
    }
}
