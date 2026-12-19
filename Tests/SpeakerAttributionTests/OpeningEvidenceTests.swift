import MeetingContract
import SpeakerAttribution
import Testing

struct OpeningEvidenceTests {
    private func word(_ text: String, _ start: Int, _ end: Int, _ quality: TimingQuality = .word) -> Word {
        Word(id: text, text: text, startMS: start, endMS: end, timingQuality: quality)
    }

    private func split(_ words: [Word], outgoing: Int, incoming: Int, disputed: Set<String> = []) -> [Turn] {
        let turns = SimpleAttributor().attribute(words: words, segments: [
            .init(localSpeaker: "outgoing", startMS: 0, endMS: outgoing),
            .init(localSpeaker: "incoming", startMS: incoming, endMS: 6_000)
        ], disputedWordIDs: disputed).turns
        #expect(turns.flatMap(\.wordIDs) == words.map(\.id))
        return turns
    }

    @Test func untimedOpeningKeepsItsEvidenceAndUsesTheFirstMeasuredTime() {
        let words = [word("Agreed.", 0, 500), Word(id: "x", text: "We"), Word(id: "y", text: "can"),
                     word("bring", 1_240, 1_500), word("chairs.", 1_530, 2_000)]
        let turns = split(words, outgoing: 790, incoming: 1_200, disputed: ["x"])
        #expect(turns.map(\.text) == ["Agreed.", "We can bring chairs."])
        #expect(turns.map(\.wordReviewReasons) == [[], [.draftFinalDisagreement]])
        #expect(turns.last?.id == "turn-x")
        #expect(turns.last?.startMS == 1_240)
    }

    @Test func sharedOpeningAndTiedWordsCarryOverlapWithThem() {
        let words = [word("Ready?", 100, 800),
                     word("All", 1_400, 1_680, .segment), word("set.", 1_400, 1_680, .segment),
                     word("We", 1_680, 1_850), word("can", 1_850, 2_120),
                     word("begin", 2_120, 2_500), word("now.", 2_500, 2_800)]
        let turns = split(words, outgoing: 2_180, incoming: 1_680)
        #expect(turns.map(\.text) == ["Ready?", "All set. We can begin now."])
        #expect(turns.map(\.speakerReviewReasons) == [[], [.overlap]])
        #expect(turns.map(\.overlap) == [false, true])
        #expect(turns.last?.startMS == 1_400)
    }

    @Test func preserveCompleteReplyAndUnreliableWideSpans() {
        let before = word("Ready?", 0, 500), anchor = word("continue", 1_900, 2_300)
        let after = word("please.", 2_300, 2_700)
        let whole = split([before, Word(id: "x", text: "No."), anchor, after],
                          outgoing: 1_000, incoming: 1_860)
        #expect(whole.first?.text == "Ready? No.")
        let coarse = split([before, word("Please", 640, 1_900, .segment), anchor, after],
                           outgoing: 1_800, incoming: 1_850)
        #expect(coarse.first?.text == "Ready? Please")
        let fragment = split([word("and", 0, 500), Word(id: "x", text: "I"), anchor, after],
                             outgoing: 1_000, incoming: 1_860)
        #expect(fragment.first?.text == "and I")
    }

    @Test func noEnglishCaseRequirementForUncasedScripts() {
        let turns = split([word("ठीक।", 0, 430), Word(id: "x", text: "मैं"),
                           word("कल", 1_100, 1_360), word("आऊँगा।", 1_360, 2_010)],
                          outgoing: 600, incoming: 1_000)
        #expect(turns.map(\.text) == ["ठीक।", "मैं कल आऊँगा।"])
    }

    @Test func measuredOverlappingStartNeedsEveryMovedWordToBeAmbiguous() {
        let words = [word("Okay.", 0, 450), word("We", 810, 990), word("will", 990, 1_200),
                     word("arrive", 1_200, 1_600), word("early.", 1_600, 2_000)]
        let tied = split(words, outgoing: 1_210, incoming: 800)
        #expect(tied.last?.text == "We will arrive early.")
        #expect(tied.last?.overlap == true)
        let independent = split(words, outgoing: 1_210, incoming: 990)
        #expect(independent.first?.text == "Okay. We will")
        #expect(independent.first?.overlap == true)
    }
}
