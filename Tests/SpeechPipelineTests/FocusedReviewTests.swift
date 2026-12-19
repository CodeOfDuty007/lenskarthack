import Testing
import MeetingContract
import SpeechText
@testable import SpeechPipeline

private func caption(_ line:String) -> [RecognizedToken] {
    line.split(separator:" ").enumerated().map { i,x in
        RecognizedToken(text:String(x),startMS:i*360,endMS:i*360+350,timing:.word)
    }
}
private func comparison(_ draft:String, _ final:String) -> ReviewedText {
    ReviewedText(tokens:caption(final),drafts:caption(draft),duration:20000,trace:nil)
}

@Test func ignoreCaptionPolishOnly() {
    #expect(comparison("I'll send the photos.","I'll send photographs.").materialWordIDs.isEmpty)
    #expect(comparison("Well I'll do it then.", "I'll do it.").materialWordIDs.isEmpty)
    #expect(!comparison("I will not approve.", "I will approve.").materialWordIDs.isEmpty)
    #expect(!comparison("Send the file Wednesday.", "Send the file Friday.").materialWordIDs.isEmpty)
    #expect(!comparison("Send 10 units.", "Send 100 units.").materialWordIDs.isEmpty)
    #expect(!comparison("I will send the letter.", "I will send the contract.").materialWordIDs.isEmpty)
}
@Test func isolatedDeadline() {
    let text = comparison("I will book a room Tuesday. I will buy coffee.",
                          "I will book a room Friday. I will buy coffee.")
    let stage = DefaultTranscriptStage(captions:DefaultCaptionStage())
    let result = stage.assemble(text,segments:[DiarizationSegment(localSpeaker:"one", startMS:0,endMS:6500)])
    #expect(result.turns.count == 2)
    #expect(result.turns.first?.wordReviewReasons == [.draftFinalDisagreement])
    #expect(result.turns.last?.wordReviewReasons == [])
    #expect(result.turns.flatMap(\.wordIDs) == text.text.words.map(\.id))
}

@Test func failedSpeakersPreserveReadableSentencesWithoutInventingLabels() {
    let source = "I can check the schedule. Can we meet on Thursday? ठीक है।"
    let text = comparison("", source)
    let result = text.unresolved()
    #expect(result.turns.map(\.text) == ["I can check the schedule.", "Can we meet on Thursday?", "ठीक है।"])
    #expect(result.turns.flatMap(\.wordIDs) == result.words.map(\.id))
    #expect(result.turns.allSatisfy { $0.status == .unresolved && $0.speakerID == nil })
    #expect(result.turns.first?.startMS == 0)
    #expect(result.turns.first?.endMS == 1790)
}

@Test func failedSpeakersDoNotCrossGapsOrProduceUnboundedRows() {
    let tokens = (0..<52).map { i in
        let start = i * 100 + (i >= 10 ? 1000 : 0)
        return RecognizedToken(text:"word",startMS:start,endMS:start+90,timing:.word)
    }
    let text = ReviewedText(tokens:tokens,drafts:[],duration:10_000,trace:nil)
    let result = text.unresolved(unclear:true)
    #expect(result.turns.map { $0.wordIDs.count } == [10,24,18])
    #expect(result.turns.allSatisfy { $0.wordReviewReasons.contains(.unclearWords) })
    #expect(result.turns.flatMap(\.wordIDs) == result.words.map(\.id))
}
