import MeetingContract
import Testing
@testable import SpeechText

private func tokens(_ sentence: String) -> [RecognizedToken] {
    sentence.split(separator: " ").map { untimed(String($0)) }
}

struct ReconciliationTests {
    @Test func repeatedWordUsesAudioToLocateTheMissingOccurrence() throws {
        let first = word("no", 100, 300), second = word("no", 600, 700)
        let draft = [first, second]
        for kept in [0, 1] {
            let result = RecognitionReview.disputes(draft: draft, final: [draft[kept]])
            let issue = try #require(result.first)
            #expect(issue.draft == [draft[1 - kept]])
            #expect(issue.audioSpan == draft[1 - kept].interval)
        }
    }

    @Test func denialAndGenuineNightInEitherDirection() throws {
        let denial = [word("Friday", 0, 500), word("nahi.", 520, 700)]
        let evening = [word("Friday", 0, 480), word("night", 500, 750)]
        for (draft, final) in [(denial, evening), (evening, denial)] {
            var captions = CaptionAssembler()
            captions.accept(sequence: 1, window: 0..<800, tokens: draft)
            captions.stop()
            let evidence = RecognitionReview.disputes(draft: captions.words, final: final)
            let dispute = try #require(evidence.first)
            #expect(evidence.count == 1)
            #expect(dispute.draftRange == 1..<2)
            #expect(dispute.finalRange == 1..<2)
            #expect(dispute.draft == [draft[1]])
            #expect(dispute.final == [final[1]])
            #expect(dispute.audioSpan == 500..<750)
            #expect(dispute.kinds == [.negation, .time])
            let result = FinalTextBuilder.build(final: final, drafts: captions.words, captureDurationMS: 800)
            #expect(result.words.map(\.text) == final.map(\.text))
            #expect(captions.words == draft)
            #expect(RecognitionReview.disputes(draft: final, final: final).isEmpty)
        }
    }

    @Test func contentDisagreementsNeedNoObjectDictionary() throws {
        for (a, b) in [("cost", "course"), ("course", "cost"), ("plan", "plant"), ("Nila", "Neela")] {
            let draft = tokens("review the \(a) sheet")
            let final = tokens("review the \(b) sheet")
            let issue = try #require(RecognitionReview.disputes(draft: draft, final: final).first)
            #expect(issue.kinds == [.objectWord])
            #expect(issue.draft == [untimed(a)])
            #expect(issue.final == [untimed(b)])
            #expect(issue.audioSpan == nil)
            #expect(RecognitionReview.disputes(draft: final, final: final).isEmpty)
        }
    }

    @Test func insertedAndDroppedNegation() throws {
        for term in ["nahi", "nahin", "na", "NO", "not", "don't", "Don’t", "नहीं", "ना"] {
            let negative = tokens("please \(term) send")
            let positive = tokens("please send")
            let removal = try #require(RecognitionReview.disputes(draft: negative, final: positive).first)
            #expect(removal.kinds == [.negation])
            #expect(removal.final.isEmpty)
            #expect(removal.finalRange == 1..<1)
            let addition = try #require(RecognitionReview.disputes(draft: positive, final: negative).first)
            #expect(addition.kinds == [.negation])
            #expect(addition.draftRange == 1..<1)
            #expect(addition.final == [untimed(term)])
        }
    }

    @Test func englishAndHindiWeekdays() {
        for day in ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday",
                    "somvaar", "somvar", "mangalwaar", "budhvar", "guruvaar", "shukravaar",
                    "shanivaar", "ravivaar", "सोमवार", "मंगलवार", "बुधवार", "गुरुवार", "शुक्रवार", "शनिवार", "रविवार"] {
            let result = RecognitionReview.disputes(draft: tokens(day), final: tokens("later"))
            #expect(result.first?.kinds.contains(.weekday) == true)
        }
    }

    @Test func timeExpressions() {
        for (a, b) in [("10:30", "11:30"), ("10pm", "11pm"), ("10 a.m.", "10 p.m."),
                       ("das baje", "gyarah baje"), ("सुबह", "शाम"), ("ten AM", "eleven AM")] {
            let result = RecognitionReview.disputes(draft: tokens(a), final: tokens(b))
            #expect(result.first?.kinds.contains(.time) == true)
        }
    }

    @Test func changedAmountsAndSeparateDisputes() throws {
        for (a, b) in [("₹50,000", "₹60,000"), ("₹500", "$500"), ("-15", "15"), ("10", "10%"),
                       ("pachaas", "saath"), ("बीस", "तीस"),
                       ("२", "३"), ("fifty", "sixty"), ("pachaas hazaar", "40000")] {
            let draft = tokens("pay \(a) on Monday")
            let final = tokens("pay \(b) on Tuesday")
            let result = RecognitionReview.disputes(draft: draft, final: final)
            #expect(result.count == 2)
            let amount = try #require(result.first)
            #expect(amount.kinds == [.number])
            #expect(amount.draft == tokens(a))
            #expect(amount.final == tokens(b))
            #expect(result.last?.kinds == [.weekday])
        }
    }

    @Test func scoringAliasesCannotHideReviewEvidence() {
        let flags = RecognitionReview.disputes(draft: tokens("das"), final: tokens("10"))
        #expect(flags.first?.kinds == [.number])
        #expect(RecognitionReview.disputes(draft: tokens("um YES! कल।"), final: tokens("yes कल")).isEmpty)
    }
}

struct ContextRecheckTests {
    @Test func entirePromiseAndOutlyingDisputeWithClamping() {
        #expect(ContextRecheck.window(disputed: 6_100..<6_500, promise: 3_000..<9_000,
                                      capture: 0..<15_000) == 1_000..<11_000)
        #expect(ContextRecheck.window(disputed: 500..<600, promise: 2_000..<9_000,
                                      capture: 400..<10_000) == 400..<10_000)
        #expect(ContextRecheck.window(disputed: 0..<1, promise: 0..<Int.max,
                                      capture: 0..<Int.max) == 0..<Int.max)
        #expect(ContextRecheck.window(disputed: 10..<20, promise: 0..<20, capture: 0..<10) == nil)
        #expect(ContextRecheck.window(disputed: 0..<0, promise: 0..<10, capture: 0..<10) == nil)
    }

    @Test func deletedTermUsesOriginalClause() throws {
        let draft = [word("done.", 0, 300), word("send", 3_000, 3_500), word("nahi", 4_000, 4_200),
                     word("करना।", 4_300, 5_000), word("later", 9_000, 9_500)]
        var final = draft
        final.remove(at: 2)
        let flag = try #require(RecognitionReview.disputes(draft: draft, final: final).first)
        #expect(ContextRecheck.window(for: flag, draft: draft, final: final,
                                      capture: 0..<10_000) == 1_000..<7_000)
    }

    @Test func unknownTimingCannotBecomeAWindow() throws {
        let draft = tokens("yes"), final = tokens("no")
        let issue = try #require(RecognitionReview.disputes(draft: draft, final: final).first)
        #expect(ContextRecheck.window(for: issue, draft: draft, final: final, capture: 0..<600) == nil)
    }
}
