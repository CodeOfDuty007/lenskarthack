import MeetingContract
import SpeechText
import Testing

struct SecondRepairTests {
    @discardableResult
    private func push(_ tokens: [RecognizedToken], _ window: Range<Int>, _ sequence: Int,
                      into live: inout LiveCaptionBuilder) throws -> LiveSnapshot {
        let snapshot = live.ingest(sequence: sequence, windowStartMS: window.lowerBound,
                                   windowEndMS: window.upperBound, tokens: tokens,
                                   elapsedMS: window.upperBound, micLevel: 0)
        return try #require(snapshot)
    }

    @Test("H2-C2-1a") func clippedAnchorKeepsProhibition() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let opening = word("email", 0, 290), verb = word("करो", 530, 910)
        try push([opening, untimed("मत"), verb], 0..<1_020, 1, into: &live)
        let view = try push([word("करो", 790, 910)], 790..<1_530, 2, into: &live)
        #expect(view.stableText + view.draftText == "email मत करो")
        #expect(live.draftTokens.contains(untimed("मत")))
        let result = FinalTextBuilder.build(final: [opening, verb], drafts: live.draftTokens, captureDurationMS: 1_530)
        #expect(result.disputes.map(\.category) == [.negation])
        #expect(result.disputes.first?.finalReading == "")
    }

    @Test("H2-C2-1b") func partialUntimedRun() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let first = [untimed("mat"), untimed("share"), word("today", 970, 1_210)]
        try push(first, 0..<1_300, 1, into: &live)
        try push(Array(first.suffix(2)), 940..<1_700, 2, into: &live)
        #expect(live.draftTokens == first)
    }

    @Test("H2-C2-1c") func newlyTimedNegative() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let anchor = word("अभी", 620, 740)
        try push([untimed("नहीं"), anchor], 0..<750, 1, into: &live)
        let timed = [word("नहीं", 370, 610), anchor]
        let view = try push(timed, 200..<950, 2, into: &live)
        #expect(view.stableText == "नहीं अभी")
        #expect(live.draftTokens == timed)
        let result = FinalTextBuilder.build(final: timed, drafts: live.draftTokens, captureDurationMS: 950)
        #expect(result.disputes.isEmpty)
    }

    @Test("H2-C2-1d") func separateComma() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        try push(["अब,", "घर", "चलो"].map(untimed), 0..<2_340, 1, into: &live)
        let view = try push(["अब", ",", "घर", "चलो", "जी"].map(untimed), 650..<3_290, 2, into: &live)
        #expect(view.stableText + view.draftText == "अब, घर चलो जी")
        #expect(live.draftTokens.filter { $0.text.contains(where: \.isLetter) }.count == 4)
    }

    @Test("H2-C2-1e") func clippedWeekday() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        try push([word("Thursday", 235, 815)], 0..<1_000, 1, into: &live)
        try push([word("Thursday", 235, 425)], 0..<425, 2, into: &live)
        #expect(live.draftTokens.map(\.text) == ["Thursday"])
    }

    @Test("H2-C2-1f") func segmentCopyAcrossEdge() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let phrase = ["अभी", "जाओ"]
        let first = phrase.map { RecognizedToken(text: $0, startMS: 20, endMS: 765, timing: .segment) }
        let second = phrase.map { RecognizedToken(text: $0, startMS: 23, endMS: 778, timing: .segment) }
        try push(first, 0..<765, 1, into: &live)
        try push(second + [word("जी", 780, 920)], 765..<1_100, 2, into: &live)
        #expect(live.draftTokens.map(\.text) == phrase + ["जी"])
        #expect(live.draftTokens.map(\.timing) == [.segment, .segment, .word])
    }

    @Test("H2-C2-1 agreement") func consecutiveAgreementOnly() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        try push(["Start", "later"].map(untimed), 0..<500, 1, into: &live)
        let second = try push(["Start", "now"].map(untimed), 0..<600, 2, into: &live)
        #expect(second.stableText == "Start")
        let third = try push(["START!", "now", "please"].map(untimed), 0..<800, 3, into: &live)
        #expect(third.stableText == "Start now")
        let fourth = try push(["Start", "soon", "please"].map(untimed), 0..<900, 4, into: &live)
        #expect(fourth.stableText.hasPrefix("Start now"))
        #expect(fourth.stableText + fourth.draftText == "Start now please")
    }

    @Test("H2-C2-1 retimed") func sequenceSurvivesRetimingInsideWindow() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let first = [word("आज", 0, 100), word("wait", 100, 430)]
        let shifted = [word("आज", 120, 240), word("wait", 240, 450)]
        try push(first, 0..<600, 1, into: &live)
        let agreed = try push(shifted, 0..<700, 2, into: &live)
        #expect(live.draftTokens == shifted)
        #expect(agreed.stableText == "आज wait")
        let updated = try push([word("WAIT!", 220, 500), word("now", 510, 620)], 200..<800, 3, into: &live)
        #expect(updated.stableText == agreed.stableText)
        #expect(updated.stableText + updated.draftText == "आज wait now")
    }

    @Test("H2-C2-1 omissions") func omissionsCannotConfirmOrDelete() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let phrase = ["send", "mat", "karo"].map(untimed)
        try push(phrase, 0..<600, 1, into: &live)
        try push([], 0..<700, 2, into: &live)
        let restored = try push(phrase, 0..<800, 3, into: &live)
        #expect(restored.stableText.isEmpty)
        let omitted = try push([phrase[0], phrase[2]], 0..<900, 4, into: &live)
        #expect(omitted.stableText == "send")
        #expect(omitted.stableText + omitted.draftText == "send mat karo")
        #expect(live.draftTokens == phrase)
    }

    @Test("H2-C2-1 punctuation") func punctuationOnlyRefresh() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        try push([word("हाँ", 10, 300)], 0..<300, 1, into: &live)
        for sequence in 2...3 {
            let view = try push([untimed("।")], 200..<500, sequence, into: &live)
            #expect(view.stableText.isEmpty)
            #expect(view.draftText == "हाँ।")
        }
    }

    @Test("H2-C2-1 unanchored") func unanchoredSlideKeepsEarlierEvidence() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        try push([untimed("मत")], 0..<600, 1, into: &live)
        try push([untimed("जाओ")], 500..<1_100, 2, into: &live)
        #expect(live.draftTokens.map(\.text) == ["मत", "जाओ"])
        // The same audio position can still be explicitly revised.
        var retry = LiveCaptionBuilder(meetingID: MeetingID())
        try push([word("wait", 500, 600)], 0..<600, 1, into: &retry)
        try push([word("stay", 500, 600)], 500..<1_100, 2, into: &retry)
        #expect(retry.draftTokens.map(\.text) == ["stay"])
    }

    @Test("H2-C2-1 committed tail") func committedTailFollowsRetimedCopies() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let original = word("Yes", 100, 350)
        try push([original], 0..<400, 1, into: &live)
        try push([original], 0..<450, 2, into: &live)
        try push([word("yes", 250, 550)], 200..<600, 3, into: &live)
        let view = try push([word("YES.", 400, 550), word("please", 600, 700)], 400..<720, 4, into: &live)
        #expect(view.stableText == "Yes")
        #expect(view.stableText + view.draftText == "Yes please")
        #expect(live.draftTokens == [original, word("please", 600, 700)])
    }

    @Test("H2-C2-2") func trailingCurrency() {
        for digits in ["72", "७२"] {
            for separator in ["", " "] {
                let a = digits + separator + "€", b = digits + separator + "£"
                let result = FinalTextBuilder.build(final: b.split(separator: " ").map { untimed(String($0)) },
                    drafts: a.split(separator: " ").map { untimed(String($0)) }, captureDurationMS: 500)
                #expect(result.disputes.map(\.category) == [.number])
                #expect(result.disputedWordIDs == Set(result.words.map(\.id)))
                #expect(WordErrorScorer.score(reference: a, hypothesis: b).edits == 1)
            }
        }
    }

    @Test("H2-C2-3") func leadingDecimal() {
        for (a, b) in [(".7", "7"), ("०.७", "7"), ("-.7", ".7"), (".७", "७"), ("+.7", ".7")] {
            let result = FinalTextBuilder.build(final: [untimed(b)], drafts: [untimed(a)], captureDurationMS: 500)
            #expect(result.disputes.map(\.category) == [.number])
            #expect(WordErrorScorer.score(reference: a, hypothesis: b).edits == 1)
        }
    }

    @Test("H2-C2-4") func spokenCurrency() {
        for amount in ["pachaas hazaar", "50 hazaar", "50000", "पचास हज़ार"] {
            for unit in ["rupaye", "rupees", "rupaiya", "rupay", "rs", "Rs.", "रुपये", "रुपए", "₹", "INR"] {
                let spoken = amount + " " + unit
                #expect(WordErrorScorer.score(reference: spoken, hypothesis: "₹५०,०००").edits == 0)
                #expect(WordErrorScorer.score(reference: "₹50,000", hypothesis: spoken).edits == 0)
            }
            #expect(WordErrorScorer.score(reference: amount, hypothesis: "₹50,000").edits == 1)
            #expect(WordErrorScorer.score(reference: "₹50,000", hypothesis: amount).edits == 1)
        }
        let score = WordErrorScorer.score(reference: "pachaas hazaar rupaye", hypothesis: "₹50,000")
        #expect(score.referenceWords == 3)
        #expect(WordErrorScorer.score(reference: "50000 Rs.", hypothesis: "₹50000", protectedWords: ["Rs"]).edits > 0)
        #expect(WordErrorScorer.score(reference: "pachaas hazaar rupees", hypothesis: "₹50000", protectedWords: ["pachaas"]).edits > 0)
    }

    @Test("H2-C2-5") func wordSeparatorsAndDiagnostics() {
        let tokens = [untimed("  चलो।  "), untimed(" \t"), word("\n now ", 300, 700), untimed("  !"), untimed("\n")]
        let result = FinalTextBuilder.build(final: tokens, drafts: tokens, captureDurationMS: 700)
        #expect(result.words.map(\.text) == ["चलो।", "now", "!"])
        #expect(result.words.map(\.id) == ["w1", "w2", "w3"])
        #expect(result.droppedWhitespaceTokenCount == 2)
        let onlyBlanks = FinalTextBuilder.build(final: [untimed(" ")], drafts: [], captureDurationMS: 0)
        #expect(onlyBlanks.words.isEmpty)
        #expect(onlyBlanks.droppedWhitespaceTokenCount == 1)
        #expect(result.disputes.isEmpty)
    }

    @Test("H2-C2-4 context") func currencyInsideSample() {
        let spoken = "send सात सौ रुपए then 42 hazaar INR tomorrow"
        let written = "send ₹700 then ₹42,000 tomorrow"
        #expect(WordErrorScorer.score(reference: spoken, hypothesis: written).edits == 0)
        #expect(WordErrorScorer.score(reference: spoken, hypothesis: "").deletions == 9)
        #expect(WordErrorScorer.score(reference: "pay INR १२ today", hypothesis: "pay 12₹ today").edits == 0)
        #expect(WordErrorScorer.score(reference: "pay 12 rupees", hypothesis: "pay 12£").edits == 1)
        #expect(WordErrorScorer.score(reference: "pay 12 rupees", hypothesis: "pay ₹12",
                                      protectedWords: ["₹"]).edits > 0)
        #expect(WordErrorScorer.score(reference: "pay 12 rupees", hypothesis: "pay ₹13").edits > 0)
    }

    @Test("H2-C2-5 IDs") func skippedWhitespaceKeepsDisputeIDs() {
        let result = FinalTextBuilder.build(final: ["  ", " send ", "\n", " 7€ "].map(untimed),
                                            drafts: ["send", " ", "7£"].map(untimed), captureDurationMS: 50)
        #expect(result.droppedWhitespaceTokenCount == 2)
        #expect(result.words.map(\.text) == ["send", "7€"])
        #expect(result.disputedWordIDs == ["w2"])
        #expect(result.disputes.first?.category == .number)
    }
}
