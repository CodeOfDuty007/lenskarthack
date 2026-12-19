import MeetingContract
import SpeechText
import Testing

struct BuilderTests {
    @Test func completeSnapshotsReplaceOverlapAndKeepGenuineRepetitions() throws {
        let id = MeetingID()
        var builder = LiveCaptionBuilder(meetingID: id)
        let go = word("go", 0, 200)
        let again = word("go", 200, 400)
        let first = builder.ingest(sequence: 0, windowStartMS: 0, windowEndMS: 700,
                                   tokens: [go, again, word("soon", 400, 650)], elapsedMS: 710, micLevel: 0.2)
        #expect(first == LiveSnapshot(meetingID: id, sequence: 0, elapsedMS: 710, micLevel: 0.2,
                                      stableText: "", draftText: "go go soon"))
        let revised = [again, word("now", 400, 660), word(" please.", 700, 900)]
        let next = builder.ingest(sequence: 3, windowStartMS: 200, windowEndMS: 900,
                                  tokens: revised, elapsedMS: 980, micLevel: 0.8)
        let snapshot = try #require(next)
        // Only the second occurrence was confirmed. It cannot commit past the first.
        #expect(snapshot.stableText.isEmpty)
        #expect(snapshot.stableText + snapshot.draftText == "go go now please.")
        #expect(snapshot.meetingID == id)
        #expect(snapshot.sequence == 3)
        #expect(snapshot.elapsedMS == 980)
        #expect(snapshot.micLevel == 0.8)
        #expect(builder.draftTokens == [go] + revised)
        builder.freeze()
        let result = FinalTextBuilder.build(final: [go] + revised, drafts: builder.draftTokens,
                                            captureDurationMS: 900)
        #expect(result.disputes.isEmpty)
    }

    @Test func staleInvalidAndFrozenWindowsCannotMutateEvidence() {
        var builder = LiveCaptionBuilder(meetingID: MeetingID())
        let draft = [word("today", 100, 300)]
        _ = builder.ingest(sequence: 5, windowStartMS: 100, windowEndMS: 300,
                           tokens: draft, elapsedMS: 300, micLevel: 0)
        for (sequence, start) in [(4, 100), (5, 100), (6, 50), (7, 501), (8, -1)] {
            let ignored = builder.ingest(sequence: sequence, windowStartMS: start, windowEndMS: 500,
                                         tokens: [], elapsedMS: 500, micLevel: 1)
            #expect(ignored == nil)
        }
        builder.freeze()
        builder.freeze()
        let late = builder.ingest(sequence: 9, windowStartMS: 100, windowEndMS: 600,
                                  tokens: [untimed("tomorrow")], elapsedMS: 600, micLevel: 1)
        #expect(late == nil)
        #expect(builder.draftTokens == draft)
        #expect(LiveCaptionBuilder(meetingID: MeetingID()).draftTokens.isEmpty)
    }

    @Test func orderedWordsKeepSourceBytesTimingAndStableIDs() throws {
        let texts = ["ब\u{093C}ाजार", " नहीं।"]
        let segment = texts.map { RecognizedToken(text: $0, startMS: 100, endMS: 300, timing: .segment) }
        var builder = LiveCaptionBuilder(meetingID: MeetingID())
        let live = builder.ingest(sequence: 1, windowStartMS: 0, windowEndMS: 300,
                                  tokens: segment, elapsedMS: 300, micLevel: 0.4)
        let display = try #require(live)
        #expect(Array(display.draftText.utf8) == Array(texts.joined().utf8))

        let late = word("अभी", 300, 400)
        let unknown = untimed("जी")
        let final = [late, unknown] + segment
        let result = FinalTextBuilder.build(final: final, drafts: [], captureDurationMS: 400)
        let ordered = [segment[0], unknown, RecognizedToken(text: "नहीं।", startMS: 100,
                                                               endMS: 300, timing: .segment), late]
        #expect(result.words.map { Array($0.text.utf8) } == ordered.map { Array($0.text.utf8) })
        #expect(result.words.map(\.timingQuality) == [.segment, .unknown, .segment, .word])
        #expect(result.words.map(\.startMS) == [100, nil, 100, 300])
        #expect(result.words.map(\.endMS) == [300, nil, 300, 400])
        #expect(Set(result.words.map(\.id)).count == 4)
        #expect(result.disputes.isEmpty)
        let replay = FinalTextBuilder.build(final: final, drafts: segment, captureDurationMS: 400)
        #expect(replay.words == result.words)
    }

    @Test func negationAndObjectChangesKeepBothReadingsInEitherDirection() throws {
        for (a, b, category) in [
            ("Friday nahi", "Friday night", RecognitionDispute.Category.negation),
            ("cost sheet", "course sheet", .objectWord)
        ] {
            for (before, after) in [(a, b), (b, a)] {
                let draft = before.split(separator: " ").map { untimed(String($0)) }
                let final = after.split(separator: " ").map { untimed(String($0)) }
                let result = FinalTextBuilder.build(final: final, drafts: draft, captureDurationMS: 500)
                let dispute = try #require(result.disputes.first)
                let index = category == .negation ? 1 : 0
                let id = result.words[index].id
                #expect(result.words.map(\.text) == final.map(\.text))
                #expect(result.disputes.count == 1)
                #expect(dispute.category == category)
                #expect(dispute.wordIDs == [id])
                #expect(dispute.draftReading == draft[index].text)
                #expect(dispute.finalReading == final[index].text)
                #expect(dispute.recheckWindow == nil)
                #expect(result.disputedWordIDs == [id])
                #expect(result.wordReviewReasons == [id: [.draftFinalDisagreement]])
                let agreement = FinalTextBuilder.build(final: final, drafts: final, captureDurationMS: 500)
                #expect(agreement.disputes.isEmpty)
                #expect(agreement.wordReviewReasons.isEmpty)
            }
        }
    }

    @Test func amountWeekdayAndClockHaveSeparateReviewEvidence() {
        let draft = ["पैंतीस", "हज़ार", "on", "Monday", "at", "11:30"].map(untimed)
        let final = ["₹34,000", "on", "Wednesday", "at", "12:30"].map(untimed)
        let result = FinalTextBuilder.build(final: final, drafts: draft, captureDurationMS: 5_000)
        #expect(result.disputes.map(\.category) == [.number, .weekday, .time])
        #expect(result.disputes.map(\.draftReading) == ["पैंतीस हज़ार", "Monday", "11:30"])
        #expect(result.disputes.map(\.finalReading) == ["₹34,000", "Wednesday", "12:30"])
        #expect(result.disputes.map(\.wordIDs) == [0, 2, 4].map { [result.words[$0].id] })
        let reverse = FinalTextBuilder.build(final: draft, drafts: final, captureDurationMS: 5_000)
        #expect(reverse.disputes.first?.wordIDs == Array(reverse.words.prefix(2).map(\.id)))
    }

    @Test func deletedNegationFlagsSurvivingWordsAndExpandsClause() throws {
        let draft = [word("Done.", 0, 300), word("Please", 3_000, 3_500), word("don't", 4_000, 4_200),
                     word("send.", 4_300, 5_000), word("Later.", 5_300, 5_500)]
        var final = draft
        final.remove(at: 2)
        let result = FinalTextBuilder.build(final: final, drafts: draft, captureDurationMS: 6_000)
        let dispute = try #require(result.disputes.first)
        #expect(dispute.category == .negation)
        #expect(dispute.finalReading.isEmpty)
        #expect(dispute.wordIDs == [result.words[1].id, result.words[2].id])
        #expect(dispute.recheckWindow == 1_000..<6_000)
        #expect(result.wordReviewReasons.count == 2)
        let empty = FinalTextBuilder.build(final: [], drafts: draft, captureDurationMS: 6_000)
        #expect(empty.words.isEmpty)
        #expect(empty.disputedWordIDs.isEmpty)
    }

    @Test func deletionAtClauseEndDoesNotFlagFollowingSentence() throws {
        let day = word("Friday", 2_500, 3_000)
        let following = word("Monday.", 6_000, 6_500)
        let draft = [day, word("nahi.", 3_000, 3_200), following]
        let result = FinalTextBuilder.build(final: [day, following], drafts: draft, captureDurationMS: 7_000)
        let dispute = try #require(result.disputes.first)
        #expect(dispute.wordIDs == [result.words[0].id])
        #expect(dispute.recheckWindow == 500..<5_200)
    }

    @Test func unknownClauseEdgesKeepKnownSegmentContext() throws {
        let segment = RecognizedToken(text: "पाँच", startMS: 2_500, endMS: 4_000, timing: .segment)
        let draft = [untimed("अभी"), segment, untimed("भेजो।")]
        let final = [untimed("अभी"), untimed("6"), untimed("भेजो।")]
        let result = FinalTextBuilder.build(final: final, drafts: draft, captureDurationMS: 7_000)
        let dispute = try #require(result.disputes.first)
        #expect(dispute.recheckWindow == 500..<6_000)
        #expect(result.words.allSatisfy { $0.timingQuality == .unknown && $0.startMS == nil && $0.endMS == nil })
    }

    @Test func retryCanReintroduceAWordAcrossTheWindowBoundaryOnlyOnce() {
        let across = word("हाँ", 100, 400)
        let next = word("चलो", 400, 600)
        var builder = LiveCaptionBuilder(meetingID: MeetingID())
        _ = builder.ingest(sequence: 1, windowStartMS: 0, windowEndMS: 400,
                           tokens: [across], elapsedMS: 400, micLevel: 0)
        _ = builder.ingest(sequence: 2, windowStartMS: 300, windowEndMS: 600,
                           tokens: [next], elapsedMS: 600, micLevel: 0)
        #expect(builder.draftTokens == [across, next])
        _ = builder.ingest(sequence: 3, windowStartMS: 300, windowEndMS: 600,
                           tokens: [across, next], elapsedMS: 610, micLevel: 0)
        #expect(builder.draftTokens == [across, next])
    }

    @Test func partialSegmentOverlapKeepsEarlierWordsWithoutSplittingTimes() {
        let first = RecognizedToken(text: "अभी", startMS: 0, endMS: 500, timing: .segment)
        let repeated = RecognizedToken(text: "जाओ", startMS: 0, endMS: 500, timing: .segment)
        let revised = RecognizedToken(text: "जाओ", startMS: 300, endMS: 800, timing: .segment)
        let tail = RecognizedToken(text: "जी", startMS: 300, endMS: 800, timing: .segment)
        var builder = LiveCaptionBuilder(meetingID: MeetingID())
        _ = builder.ingest(sequence: 1, windowStartMS: 0, windowEndMS: 500,
                           tokens: [first, repeated], elapsedMS: 500, micLevel: 0)
        _ = builder.ingest(sequence: 2, windowStartMS: 300, windowEndMS: 800,
                           tokens: [revised, tail], elapsedMS: 800, micLevel: 0)
        #expect(builder.draftTokens == [first, revised, tail])
    }
}
