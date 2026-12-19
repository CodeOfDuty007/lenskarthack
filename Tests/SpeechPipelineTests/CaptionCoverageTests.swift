import Testing
import MeetingContract
import SpeechText
@testable import SpeechPipeline

private func timed(_ text: String, at start: Int) -> [RecognizedToken] {
    text.split(separator:" ").enumerated().map { index, word in
        let time = start + 200 * index
        return RecognizedToken(text:String(word),startMS:time,endMS:time+190,timing:.word)
    }
}

@Test func minimizedSpeechIsNotAnAlternativeReading() async throws {
    let id = MeetingID()
    let stage = DefaultCaptionStage()
    let first = timed("We meet Monday.",at:0)
    let last = timed("Send 14 photos.",at:61_000)
    let hidden = timed("I will not sign. I'll book a room by Friday at noon.",at:30_000)
    _ = await stage.snapshot(meetingID:id,sequence:1,window:0..<1_000,micLevel:0.1,tokens:first)
    _ = await stage.snapshot(meetingID:id,sequence:2,window:0..<1_200,micLevel:0.1,tokens:first)
    let stale = await stage.snapshot(meetingID:id,sequence:1,window:0..<61_000,micLevel:0.1,tokens:hidden)
    #expect(stale == nil)
    _ = await stage.snapshot(meetingID:id,sequence:3,window:61_000..<62_000,micLevel:0.1,tokens:last)
    await stage.freeze()
    let preview = await stage.preview(for:id)
    #expect(preview.windows == [0..<1_200,61_000..<62_000])
    #expect(await stage.preview(for:MeetingID()).windows.isEmpty)
    let all = first + hidden + last
    let segments = [DiarizationSegment(localSpeaker:"one",startMS:0,endMS:62_000)]
    let source = DefaultTranscriptStage(captions:stage)
    let matched = try await source.assemble(meetingID:id,tokens:all,segments:segments,captureDurationMS:62_000)
    #expect(matched.words.map(\.text) == all.map(\.text))
    #expect(matched.turns.flatMap(\.wordIDs) == matched.words.map(\.id))
    #expect(matched.turns.allSatisfy { !$0.wordReviewReasons.contains(.draftFinalDisagreement) })
    #expect(matched.reviewItems.isEmpty)
    let changed = timed("We meet Tuesday.",at:0) + hidden + timed("Send 40 photos.",at:61_000)
    let final = try await source.assemble(meetingID:id,tokens:changed,segments:segments,captureDurationMS:62_000)
    let disputed = final.turns.filter { $0.wordReviewReasons.contains(.draftFinalDisagreement) }
    #expect(!disputed.isEmpty)
    #expect(final.turns.flatMap(\.wordIDs) == matched.words.map(\.id))
    // Anchored changes are carried by the turn and do not also appear
    // in the standalone review list for unanchored deletions.
    #expect(final.reviewItems.isEmpty)
    let compared = FinalTextBuilder.build(final:changed,drafts:preview.tokens,captureDurationMS:62_000,
                                          previewWindows:preview.windows,checkCancellation:{})
    #expect(compared.disputes.map(\.finalReading) == ["Tuesday.", "40"])
    #expect(compared.disputes.map(\.draftReading) == ["Monday.", "14"])
    #expect(compared.disputedWordIDs == [final.words[2].id,final.words[first.count + hidden.count + 1].id])
    #expect(disputed.allSatisfy { Set($0.wordIDs).isDisjoint(with: Set(final.words[first.count..<(first.count+hidden.count)].map(\.id))) })
}

@Test func unpreviewedTailStaysWholeAndReviewUsesGlobalIDs() throws {
    let first = timed("Monday is fine.",at:0)
    let middle = timed("I will send 15 invoices.",at:40_000)
    let end = timed("This is not final. We meet Friday.",at:59_000)
    let final = first + middle + end
    let result = FinalTextBuilder.build(final:final, drafts:first, captureDurationMS:61_000,
        previewWindows:[0..<2_000], checkCancellation:{})
    #expect(result.disputes.isEmpty && result.words.count == final.count)
    let second = FinalTextBuilder.build(final:final, drafts:timed("I will send 17 invoices.",at:40_000),
        captureDurationMS:61_000,previewWindows:[40_000..<42_000],checkCancellation:{})
    let change = try #require(second.disputes.first)
    #expect(second.words == result.words)
    #expect(change.wordIDs == [result.words[first.count+3].id])
    #expect(change.categories.contains(.number))
    #expect(change.recheckWindow?.contains(40_680) == true)
    #expect(change.finalReading == "15")
    // Without timestamps a preview must not be silently discarded.
    let unknown = [RecognizedToken(text:"Monday", timing:.unknown)]
    let fallback = FinalTextBuilder.build(final:[RecognizedToken(text:"Tuesday", timing:.unknown)],
        drafts:unknown,captureDurationMS:61_000,previewWindows:[0..<1_000,60_000..<61_000],
        checkCancellation:{})
    #expect(fallback.disputes.first?.categories.contains(.weekday) == true)
}

@Test func coveredButMissingWordsStillWarn() throws {
    let first = timed("It is not approved.",at:0)
    let middle = timed("This is a separate conversation.",at:30_000)
    let end = timed("The meeting is on Monday.",at:60_000)
    let result = FinalTextBuilder.build(final:timed("It is approved.",at:0) + middle + end,
        drafts:first + end, captureDurationMS:62_000,previewWindows:[0..<1_000,60_000..<62_000],
        checkCancellation:{})
    let dispute = try #require(result.disputes.first)
    #expect(dispute.categories.contains(.negation))
    #expect(!dispute.wordIDs.isEmpty && Set(dispute.wordIDs).isSubset(of: Set(result.words.prefix(3).map(\.id))))
    #expect(result.words.count == 3+middle.count+end.count)
}
