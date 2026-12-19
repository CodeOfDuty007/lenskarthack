import MeetingContract
import SpeakerAttribution
import Testing

struct TurnBoundaryTests {
    private func result(_ phrase: String, splits: [Int], width: Int = 200,
                        gapAt: Int? = nil, disputed: Set<String> = []) -> [Turn] {
        let words: [Word] = phrase.split(separator: " ").enumerated().map { i, word in
            let offset = i * width + (i >= (gapAt ?? Int.max) ? 600 : 0)
            return Word(id:String(i),text:String(word),startMS:offset,endMS:offset + width,timingQuality:.word)
        }
        let starts = [0] + splits
        let ends = splits + [words.count]
        let segments = starts.indices.map { i in
            DiarizationSegment(localSpeaker:String(i),startMS:words[starts[i]].startMS!,
                               endMS:words[ends[i]-1].endMS!)
        }
        let turns = SimpleAttributor().attribute(words:words,segments:segments,disputedWordIDs:disputed).turns
        #expect(turns.flatMap(\.wordIDs) == words.map(\.id))
        return turns
    }

    @Test func delayedBoundaryKeepsFirstPersonOwnership() {
        let turns = result("The hall is open. I've already checked it.",splits:[6],disputed:["4"])
        #expect(turns.map(\.text) == ["The hall is open.","I've already checked it."])
        #expect(turns.map(\.wordReviewReasons) == [[],[.draftFinalDisagreement]])
        #expect(turns.last?.id == "turn-4")
        #expect(turns.last?.startMS == 800)
    }

    @Test func earlyBoundaryKeepsEndOfQuestion() {
        let turns = result("Should we order another chair today? Sounds good to me.",splits:[3])
        #expect(turns.map(\.text) == ["Should we order another chair today?","Sounds good to me."])
    }

    @Test func boundedShiftCannotCrossAPauseOrAnEntireReply() {
        let phrase = "The hall is open. I've already checked it."
        #expect(result(phrase,splits:[6],gapAt:6).first?.wordIDs.count == 6)
        #expect(result(phrase,splits:[6],width:800).first?.wordIDs.count == 6)
        #expect(result("Do you agree? Yes. Then let's go.",splits:[3,4]).count == 3)
        let words = ["Ready?", "Yes.", "Good."].enumerated().map { i,text in
            Word(id:String(i),text:text,startMS:i*320,endMS:i*320+300,timingQuality:.word)
        }
        let turns = SimpleAttributor().attribute(words:words, segments:[
            .init(localSpeaker:"a",startMS:0,endMS:300),
            .init(localSpeaker:"b",startMS:320,endMS:620),
            .init(localSpeaker:"a",startMS:640,endMS:940)
        ]).turns
        #expect(turns.map { $0.speakerID?.rawValue } == ["voice-1","voice-2","voice-1"])
    }

    @Test func onlyShortContinuousTerminalJitterIsFolded() {
        #expect(result("We can bring the charts.",splits:[4]).count == 1)
        #expect(result("We can bring the charts.",splits:[4],width:500).count == 2)
        #expect(result("We can bring them. yes.",splits:[4]).count == 2)
        #expect(result("We can bring the charts.",splits:[4],gapAt:4).count == 2)
    }
}
