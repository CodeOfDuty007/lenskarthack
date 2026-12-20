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
@Test func weakReadingKeepsSpeechAndSpeakerWithoutInventingADispute() {
    var words = caption("We could send Wednesday.")
    for index in words.indices { words[index].uncertainWording = true }
    let reviewed = ReviewedText(tokens: words,drafts:[],duration:2_000,trace:nil)
    let result = DefaultTranscriptStage(captions:DefaultCaptionStage()).assemble(reviewed,
        segments:[DiarizationSegment(localSpeaker:"a", startMS:0, endMS:2_000)])
    #expect(result.turns.count == 1)
    #expect(result.turns.first?.text == "We could send Wednesday.")
    #expect(result.turns.first?.speakerID != nil)
    #expect(result.turns.first?.wordReviewReasons == [.unclearWords])
    #expect(result.reviewItems.isEmpty)
    #expect(reviewed.unresolved().turns.first?.wordReviewReasons == [.unclearWords])
    #expect(reviewed.text.wordReviewReasons.count == words.count)
}

@Test func wordingWarningSurvivesShorteningASharedTimestamp() {
    var approximate = RecognizedToken(text:"hello",startMS:0,endMS:1_200,timing:.segment)
    approximate.uncertainWording = true
    let word = RecognizedToken(text:"well", startMS:0,endMS:500,timing:.word)
    let result = FinalTextBuilder.build(final:[word,approximate],drafts:[],captureDurationMS:1_200)
    #expect(result.words.last?.startMS == 500)
    #expect(result.uncertainWordIDs == ["w2"])
}

@Test func weakTokensFollowTheirWordThroughOrderingAndDisagreements() throws {
    var words = caption("We can send Thursday. I will book the hall.")
    words[3].uncertainWording = true
    words.swapAt(2,3)
    words.insert(RecognizedToken(text:"  ", timing:.unknown), at:1)
    let read = ReviewedText(tokens:words,drafts:caption("We can send Friday. I will book the hall."),duration:6_000,trace:nil)
    #expect(read.text.words[3].text == "Thursday.")
    #expect(read.text.uncertainWordIDs == ["w4"])
    #expect(read.text.wordReviewReasons["w4"] == [.draftFinalDisagreement,.unclearWords])
    let result = DefaultTranscriptStage(captions:DefaultCaptionStage()).assemble(read,
        segments:[DiarizationSegment(localSpeaker:"a",startMS:0,endMS:6_000)])
    #expect(result.turns.first?.wordReviewReasons == [.draftFinalDisagreement,.unclearWords])
    #expect(result.turns.last?.wordReviewReasons == [])
    let custom = try read.applyingReview(to:result)
    #expect(custom.turns.first?.wordReviewReasons == [.draftFinalDisagreement,.unclearWords])
    #expect(custom.turns.last?.wordReviewReasons == [])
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
