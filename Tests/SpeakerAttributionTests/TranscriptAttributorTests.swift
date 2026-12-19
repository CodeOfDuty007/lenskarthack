import MeetingContract
import SpeakerAttribution
import Testing

struct TranscriptAttributorTests {
    private let attributor = TranscriptAttributor()

    private func word(_ id: WordID, _ text: String, _ start: Int, _ end: Int) -> Word {
        Word(id: id, text: text, startMS: start, endMS: end, timingQuality: .word)
    }

    private func segment(_ label: String, _ start: Int, _ end: Int) -> DiarizationSegment {
        DiarizationSegment(localSpeaker: label, startMS: start, endMS: end)
    }

    @Test func consecutiveCoverageAndLead() throws {
        func split(_ boundary: Int, _ thresholds: CoverageThresholds = .init()) -> AttributedTranscript {
            TranscriptAttributor(thresholds: thresholds).attribute(
                words: [word("w", "हाँ", 0, 400)],
                segments: [segment("z", 0, boundary), segment("a", boundary, 400)]
            )
        }
        let clear = split(300)
        let first = try #require(clear.speakerIDByLocalLabel["z"])
        #expect(clear.turns.first?.speakerID == first)
        #expect(clear.turns.first?.status == .resolved)
        #expect(clear.turns.first?.overlap == false)
        #expect(split(240).turns.first?.status == .resolved)
        let close = try #require(split(210).turns.first)
        #expect(close.speakerID == nil && close.status == .unresolved)
        #expect(close.speakerReviewReasons == [.lowCoverage, .narrowLead])
        #expect(split(210, .init(minCoverage: 0.525, minLead: 0.05)).turns.first?.status == .resolved)
        let tie = try #require(split(200, .init(minCoverage: 0, minLead: 0)).turns.first)
        #expect(tie.speakerID == nil && tie.speakerReviewReasons == [.narrowLead])
    }
}

extension TranscriptAttributorTests {
    @Test func quietCorrectionAndReturningSpeaker() throws {
        let words = [word("w1", "Friday", 0, 940), word("w2", "nahi", 940, 1000),
                     word("w3", "Monday?", 1000, 2400)]
        let segments = [segment("9", 1000, 2400), segment("1", 940, 1000), segment("9", 0, 940)]
        let model = TranscriptAttributor(thresholds: .init(voiceCheckMinimumMS: 500))
        let result = model.attribute(words: words, segments: segments, disputedWordIDs: ["w2"])
        let loud = try #require(result.speakerIDByLocalLabel["9"])
        let quiet = try #require(result.speakerIDByLocalLabel["1"])
        #expect(result.speakerIDs == [loud, quiet])
        #expect(loud != quiet)
        #expect(Set(result.speakerIDs.map(\.rawValue)).isDisjoint(with: ["9", "1"]))
        #expect(result.turns.map(\.text) == words.map(\.text))
        #expect(result.turns.map(\.speakerID) == [loud, quiet, loud])
        #expect(result.turns.map(\.wordIDs) == [["w1"], ["w2"], ["w3"]])
        #expect(Set(result.turns.map(\.id)).count == 3)
        #expect(result.turns.map(\.speakerReviewReasons) == [[], [.tooShortForVoiceCheck], []])
        #expect(result.turns.map(\.wordReviewReasons) == [[], [.draftFinalDisagreement], []])

        let gap = model.attribute(words: words, segments: segments.filter { $0.localSpeaker == "9" })
        #expect(gap.turns.map(\.id) == result.turns.map(\.id))
        #expect(gap.turns.map(\.speakerID) == [loud, nil, loud])
        #expect(gap.turns[1].speakerReviewReasons == [.insufficientEvidence])
    }

    @Test func switchInsideSentenceAndVerbatimText() {
        let words = [word("first", "कल", 0, 100), word("second", "  तक", 100, 300),
                     word("third", " yes", 300, 400), word("last", "?", 400, 410)]
        let segments = [segment("z", 0, 300), segment("a", 300, 900)]
        let model = TranscriptAttributor(thresholds: .init(voiceCheckMinimumMS: 300))
        let result = model.attribute(words: words, segments: segments, disputedWordIDs: ["last"])
        #expect(result.turns.map(\.wordIDs) == [["first", "second"], ["third", "last"]])
        #expect(result.turns.map(\.text) == ["कल  तक", " yes?"])
        #expect(result.turns.map(\.startMS) == [0, 300])
        #expect(result.turns.map(\.endMS) == [300, 410])
        #expect(result.turns.map(\.status) == [.resolved, .resolved])
        #expect(result.turns.map(\.speakerID) == result.speakerIDs.map(Optional.some))
        #expect(result.turns.map(\.wordReviewReasons) == [[], [.draftFinalDisagreement]])
        // Short second fragment has enough clean same-voice context.
        #expect(result.turns.allSatisfy { $0.speakerReviewReasons.isEmpty })
    }

    @Test func overlapDoesNotHideDisagreement() throws {
        let result = attributor.attribute(
            words: [word("1", "हाँ", 0, 100), word("2", " no", 100, 200), word("3", "?", 200, 300)],
            segments: [segment("x", 0, 300), segment("y", 199, 200)], disputedWordIDs: ["2"]
        )
        #expect(result.turns.map(\.overlap) == [false, true, false])
        #expect(result.turns.map(\.status) == [.resolved, .overlap, .resolved])
        let disputed = try #require(result.turns.first { $0.overlap })
        #expect(disputed.speakerID == nil)
        #expect(disputed.wordReviewReasons == [.draftFinalDisagreement])
        #expect(disputed.speakerReviewReasons == [.overlap])
        let voice = try #require(result.speakerIDByLocalLabel["x"])
        let score = TurnScorer(openings: [(voice, 1)]).score([
            ReferenceContribution(1, result.turns.map(\.speakerID)), .init(2, [])
        ])
        #expect(score.outcomes == [.unresolved, .missing])
        #expect(score.perSpeaker[1] == TurnRate(correct: 0, total: 1))
        #expect(score.overall == TurnRate(correct: 0, total: 2))
        #expect(!score.meetsRateThresholds)
    }

    @Test func coarseMissingUnknownAndInvalidTiming() {
        let words = [
            Word(id: "a", text: "नहीं", startMS: 0, endMS: 300, timingQuality: .segment),
            Word(id: "b", text: " later", startMS: 0, endMS: 300),
            Word(id: "c", text: "?", endMS: 300, timingQuality: .word),
            Word(id: "d", text: "now", startMS: 300, timingQuality: .word),
            word("e", "!", 400, 400)
        ]
        let turns = attributor.attribute(words: words, segments: [segment("solo", 0, 500)]).turns
        #expect(turns.map(\.text) == words.map(\.text))
        #expect(turns.allSatisfy { $0.speakerID == nil && $0.status == .unresolved })
        #expect(turns.map(\.startMS) == words.map(\.startMS))
        #expect(turns.map(\.endMS) == words.map(\.endMS))
        #expect(turns.map(\.speakerReviewReasons) == [
            [.insufficientEvidence], [.insufficientEvidence], [.invalidTiming], [.invalidTiming], [.invalidTiming]
        ])
    }

    @Test func segmentOverlapCannotProveWordOverlap() throws {
        let coarse = Word(id: "w", text: "हाँ", startMS: 0, endMS: 800, timingQuality: .segment)
        let result = attributor.attribute(
            words: [coarse], segments: [segment("a", 0, 800), segment("b", 650, 700)]
        )
        let turn = try #require(result.turns.first)
        #expect(turn.speakerID == nil && turn.status == .unresolved)
        #expect(turn.overlap)
        #expect(turn.speakerReviewReasons == [.insufficientEvidence, .overlap])
    }

    @Test func stableTiesAndUnknownSlots() {
        let words = [word("late", "end", 400, 500), Word(id: "u", text: "maybe"),
                     word("z", "first", 100, 180), word("a", " second", 100, 150)]
        let segments = [segment("z", 100, 180), segment("a", 400, 500)]
        let result = attributor.attribute(words: words, segments: segments)
        #expect(result.turns.map(\.wordIDs) == [["z"], ["u"], ["a"], ["late"]])
        #expect(result.turns[1].startMS == nil && result.turns[1].endMS == nil)
        #expect(result.turns == Turn.ordered(result.turns))
        let replay = attributor.attribute(words: words, segments: segments.reversed())
        #expect(replay.turns == result.turns)
        #expect(replay.speakerIDByLocalLabel == result.speakerIDByLocalLabel)
    }

    @Test func noSpeech() {
        for segments in [[], [segment("x", 0, 100)]] {
            let result = attributor.attribute(words: [], segments: segments)
            #expect(result.turns.isEmpty && result.speakerIDs.isEmpty)
            #expect(result.speakerIDByLocalLabel.isEmpty)
        }
    }
}

extension TranscriptAttributorTests {
    @Test func renumberedVoicesAndLateJoiner() throws {
        let words = [word("1", "हाँ", 0, 100), word("2", "okay", 100, 500),
                     word("3", "later", 500, 900), word("4", "और", 900, 1400)]
        let original = attributor.attribute(
            words: Array(words.prefix(3)),
            segments: [segment("0", 0, 100), segment("1", 100, 500), segment("0", 500, 900)]
        )
        let first = try #require(original.speakerIDByLocalLabel["0"])
        let second = try #require(original.speakerIDByLocalLabel["1"])
        // A revised opening changes first appearance order. Most of the first
        // voice's evidence is later in the meeting.
        let rerun = attributor.attribute(
            words: words,
            segments: [segment("0", 0, 500), segment("1", 500, 900), segment("2", 900, 1400)]
        )
        let result = attributor.reconcile(rerun, with: original, confirmedNewLocalLabels: ["2"])
        let mapped = result.transcript
        #expect(result.ambiguousLocalLabels.isEmpty)
        #expect(mapped.speakerIDByLocalLabel["0"] == second)
        #expect(mapped.speakerIDByLocalLabel["1"] == first)
        let joiner = try #require(mapped.speakerIDByLocalLabel["2"])
        #expect(!original.speakerIDs.contains(joiner))
        #expect(mapped.speakerIDs == [second, first, joiner])
        #expect(mapped.turns.map(\.speakerID) == [second, first, joiner])
        #expect(mapped.turns.map(\.id) == rerun.turns.map(\.id))
        #expect(mapped.turns.map(\.wordIDs) == rerun.turns.map(\.wordIDs))
        #expect(mapped.turns.map(\.text) == rerun.turns.map(\.text))
        #expect(attributor.reconcile(rerun, with: mapped).transcript.turns == mapped.turns)
    }

    @Test func globalMatchingUsesActivityOutsideWords() throws {
        let words = [word("1", "हाँ", 0, 90), word("2", "no", 90, 160)]
        let original = attributor.attribute(words: words, segments: [
            segment("a", 0, 160), segment("b", 160, 240)
        ])
        let rerun = attributor.attribute(words: words, segments: [
            segment("x", 0, 90), segment("x", 0, 90), segment("x", 160, 240), segment("y", 90, 160)
        ])
        // The shortest intended shared anchor in this fixture is 70 ms.
        let resolver = TranscriptAttributor(thresholds: .init(voiceCheckMinimumMS: 70))
        let mapped = resolver.reconcile(rerun, with: original).transcript
        // 80 + 70 is greater than 90 + 0. The duplicate contributes once.
        let a = try #require(original.speakerIDByLocalLabel["a"])
        let b = try #require(original.speakerIDByLocalLabel["b"])
        #expect(mapped.turns.map(\.speakerID) == [b, a])
    }

    @Test func tiedIdentityIsWithheldAndUnrelatedVoiceSurvives() {
        let attributor = TranscriptAttributor(thresholds: .init(voiceCheckMinimumMS: 100))
        let words = [word("1", "हाँ", 0, 100), word("2", " yes", 100, 200), word("3", "?", 200, 300)]
        let original = attributor.attribute(words: words, segments: [
            segment("a", 0, 100), segment("b", 100, 200), segment("c", 200, 300)
        ])
        let rerun = attributor.attribute(words: words, segments: [
            segment("a", 0, 200), segment("new", 200, 300)
        ], disputedWordIDs: ["2"])
        let result = attributor.reconcile(rerun, with: original)
        #expect(result.ambiguousLocalLabels == ["a"])
        let mapped = result.transcript
        #expect(mapped.speakerIDByLocalLabel["a"] == nil)
        #expect(mapped.speakerIDs == Array(original.speakerIDs.suffix(1)))
        #expect(mapped.turns.map(\.speakerID) == [nil, original.speakerIDByLocalLabel["c"]])
        #expect(mapped.turns.map(\.status) == [.unresolved, .resolved])
        #expect(mapped.turns.map(\.speakerReviewReasons) == [[.ambiguousMapping], []])
        #expect(mapped.turns.map(\.wordReviewReasons) == [[.draftFinalDisagreement], []])
        #expect(mapped.turns.map(\.id) == rerun.turns.map(\.id))
        #expect(mapped.turns.map(\.text) == ["हाँ yes", "?"])
    }

    @Test func absentIDsStayReservedAcrossReruns() {
        func single(_ start: Int) -> AttributedTranscript {
            attributor.attribute(words: [word("w", "yes", start, start + 50)],
                                 segments: [segment("0", start, start + 50)])
        }
        let first = single(0)
        let second = attributor.reconcile(single(50), with: first, confirmedNewLocalLabels: ["0"]).transcript
        let third = attributor.reconcile(single(100), with: second, confirmedNewLocalLabels: ["0"]).transcript
        #expect(Set(first.speakerIDs + second.speakerIDs + third.speakerIDs).count == 3)
    }
}
