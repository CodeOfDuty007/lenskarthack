import MeetingContract
import SpeechText
import Testing

struct RepairTests {
    @Test("H-C2-1") func H_C2_1_untimedEvidence() throws {
        for end in [200, 400] {
            let a = word("send", 0, end), b = word("today", 600, 800)
            let draft = [a, untimed("nahi"), b]
            var live = LiveCaptionBuilder(meetingID: MeetingID())
            _ = live.ingest(sequence: 1, windowStartMS: 0, windowEndMS: 800, tokens: draft,
                            elapsedMS: 800, micLevel: 0)
            let update = live.ingest(sequence: 2, windowStartMS: 600, windowEndMS: 1_000, tokens: [b],
                                     elapsedMS: 1_000, micLevel: 0)
            let snapshot = try #require(update)
            #expect(snapshot.stableText + snapshot.draftText == "send nahi today")
            #expect(live.draftTokens == draft)
            live.freeze()
            let result = FinalTextBuilder.build(final: [a, b], drafts: live.draftTokens, captureDurationMS: 1_000)
            #expect(result.disputes.map(\.category) == [.negation])
            #expect(result.disputes.first?.draftReading == "nahi")
            #expect(result.disputes.first?.finalReading == "")
            #expect(result.disputedWordIDs == Set(result.words.map(\.id)))
        }
    }

    private func refresh(_ initial: [RecognizedToken], _ next: [RecognizedToken],
                         _ original: Range<Int>, _ retry: Range<Int>) -> [RecognizedToken] {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        _ = live.ingest(sequence: 1, windowStartMS: original.lowerBound, windowEndMS: original.upperBound,
                        tokens: initial, elapsedMS: original.upperBound, micLevel: 0)
        _ = live.ingest(sequence: 2, windowStartMS: retry.lowerBound, windowEndMS: retry.upperBound,
                        tokens: next, elapsedMS: max(original.upperBound, retry.upperBound), micLevel: 0)
        return live.draftTokens
    }

    @Test("H-C2-2") func H_C2_2_overlapIdentity() {
        let original = "we will go to the park today".split(separator: " ").map { untimed(String($0)) }
        for ending in ["today.", "Today!"] {
            let revised = Array(original.dropLast()) + [untimed(ending)]
            #expect(refresh(original, revised, 0..<2_800, 1_400..<3_400) == revised)
        }
        let first = word("yes", 0, 300)
        for text in ["yes", "Yes!"] {
            let jitter = word(text, 0, 301)
            #expect(refresh([first], [jitter], 0..<400, 300..<600).count == 1)
        }
        for start in [299, 300] {
            let next = word("yes", start, 600)
            #expect(refresh([first], [next], 0..<400, 300..<600) == [first, next])
        }
    }

    @Test("H-C2-3") func H_C2_3_shortRetry() {
        let first = word("come", 0, 200), last = word("along", 200, 600)
        for end in [201, 399, 599] {
            let result = refresh([first, last], [first], 0..<600, 0..<end)
            // Omission alone cannot replace the last word, even for a long retry.
            #expect(result == [first, last])
        }
        #expect(refresh([first, last], [first, last], 0..<600, 0..<201) == [first, last])
    }

    @Test("H-C2-4") func H_C2_4_prohibitives() {
        for term in ["मत", "mat", "नहीं", "नही", "ना", "na", "nahi", "nahin"] {
            let result = FinalTextBuilder.build(final: ["email", "karo"].map(untimed),
                                                drafts: ["email", term, "karo"].map(untimed),
                                                captureDurationMS: 500)
            #expect(result.disputes.first?.category == .negation, "prohibitive: \(term)")
        }
    }

    @Test("H-C2-5") func H_C2_5_separateUnits() {
        for n in ["50", "५०"] {
            for (before, after) in [(["₹", n], ["$", n]), (["Rs", n], [n]), (["$", n], [n]),
                                    ([n, "%"], [n]), (["-", n], [n]), (["−", n], ["+", n])] {
                for (a, b) in [(before, after), (after, before)] {
                    let result = FinalTextBuilder.build(final: b.map(untimed), drafts: a.map(untimed),
                                                        captureDurationMS: 1_000)
                    #expect(result.disputes.map(\.category) == [.number])
                    #expect(result.disputedWordIDs == Set(result.words.map(\.id)))
                }
            }
        }
    }

    @Test("H-C2-6") func H_C2_6_semanticWER() {
        for (a, b) in [("₹50", "$50"), ("50%", "50"), ("-5", "5"), ("+५", "५"), ("₹५०", "५०")] {
            #expect(WordErrorScorer.score(reference: a, hypothesis: b).edits == 1)
            #expect(WordErrorScorer.score(reference: b, hypothesis: a).edits == 1)
        }
        #expect(WordErrorScorer.score(reference: "₹५०, OK!", hypothesis: "₹50 ok").edits == 0)
        #expect(WordErrorScorer.score(reference: "pachaas hazaar", hypothesis: "₹50,000").edits > 0)
    }

    @Test("H-C2-7") func H_C2_7_compoundDigits() {
        for factor in ["50", "५०"] {
            let expression = factor + " hazaar"
            #expect(WordErrorScorer.score(reference: expression, hypothesis: "50000").edits == 0)
            #expect(WordErrorScorer.score(reference: "50000", hypothesis: expression).edits == 0)
        }
    }

    @Test("H-C2-8") func H_C2_8_phraseEndState() {
        var delay = CaptionDelay(phraseEndMS: 285_000)
        delay.observe(atMS: 284_600, correct: true)
        delay.observe(atMS: 284_900, correct: false)
        #expect(delay.missed)
        delay.observe(atMS: 288_001, correct: true)
        #expect(delay.delayMS == 3_001)
        #expect(!delay.withinThreeSeconds)
        #expect(delay.regressionsMS == [284_900])
    }

    @Test("H-C2-9") func H_C2_9_captureCutoff() {
        let early = CaptionDelay(phraseEndMS: 1_000, firstCorrectMS: 1_100)
        let late = CaptionDelay(phraseEndMS: 299_000, firstCorrectMS: 300_001)
        let atStop = CaptionDelay(phraseEndMS: 299_000, firstCorrectMS: 300_000)
        let nine = Array(repeating: early, count: 9)
        #expect(late.liveDelayMS(captureEndMS: 300_000) == nil)
        #expect(atStop.liveDelayMS(captureEndMS: 300_000) == 1_000)
        #expect(!CaptionDelay.passesMeeting(nine + [late], captureEndMS: 300_000))
        #expect(CaptionDelay.passesMeeting(nine + [atStop], captureEndMS: 300_000))
        let eight = Array(repeating: early, count: 7) + [atStop, CaptionDelay(phraseEndMS: 30_000)]
        #expect(!CaptionDelay.passesMeeting(eight + [late], captureEndMS: 300_000))
    }
}
