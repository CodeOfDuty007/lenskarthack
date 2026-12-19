import MeetingContract
import Testing
@testable import SpeakerAttribution

struct RepairRegressionTests {
    private let attributor = TranscriptAttributor()

    private func attribute(_ timeline: SpeakerTimeline, _ words: [TimedWord],
                           using model: TranscriptAttributor = .init()) -> AttributedTranscript {
        model.attribute(words: words.map {
            Word(id: String($0.id), text: $0.text, startMS: $0.startMS, endMS: $0.endMS, timingQuality: .word)
        }, segments: timeline.original.map {
            DiarizationSegment(localSpeaker: String($0.label), startMS: $0.startMS, endMS: $0.endMS)
        })
    }

    @Test("H-C3-1") func H_C3_1_mergedLabel() {
        let old = SpeakerTimeline([.init(2, 0, 1800), .init(3, 2000, 3600)])
        let merged = SpeakerTimeline([.init(7, 0, 1800), .init(7, 2000, 3600)])
        let words = [TimedWord(id: 4, text: "yes", startMS: 0, endMS: 1800),
                     TimedWord(id: 5, text: "no", startMS: 2000, endMS: 3600)]
        for pass in [SpeakerTimeline.Pass.fullTimeline, .window(confirmedNew: [])] {
            let matches = merged.reconcile(against: old, pass: pass)
            #expect(matches[7] == .review(.ambiguousOrSplit))
            let decisions = merged.fragments(words).map { $0.meetingDecision(using: matches).label }
            #expect(decisions == [nil, nil])
        }
        let result = attributor.reconcile(attribute(merged, words), with: attribute(old, words))
        #expect(result.ambiguousLocalLabels == ["7"])
        #expect(result.transcript.turns.map(\.status) == [.unresolved, .unresolved])
        #expect(result.transcript.turns.allSatisfy {
            $0.speakerID == nil && $0.speakerReviewReasons.contains(.ambiguousMapping)
        })
    }

    @Test("H-C3-2") func H_C3_2_crossTalkCannotReverseOpenings() {
        let old = SpeakerTimeline([.init(2, 0, 1000), .init(3, 1000, 2000),
                                   .init(2, 2000, 5000), .init(3, 5000, 8000)])
        let rerun = SpeakerTimeline([.init(7, 0, 999), .init(8, 999, 1000),
                                     .init(8, 1000, 1999), .init(7, 1999, 2000),
                                     .init(8, 2000, 5000), .init(7, 5000, 8000),
                                     .init(9, 2000, 8000)])
        let words = [TimedWord(id: 1, text: "one", startMS: 0, endMS: 999),
                     TimedWord(id: 2, text: "two", startMS: 1000, endMS: 1999)]
        let matches = rerun.reconcile(against: old, pass: .fullTimeline)
        #expect(matches[7] == .existing(2))
        #expect(matches[8] == .existing(3))
        let reverse = old.reconcile(against: rerun, pass: .fullTimeline)
        #expect(reverse[2] == .existing(7))
        #expect(reverse[3] == .existing(8))
        let previous = attribute(old, words)
        let result = attributor.reconcile(attribute(rerun, words), with: previous)
        #expect(result.transcript.turns.map(\.speakerID) == previous.turns.map(\.speakerID))
    }

    @Test("H-C3-3") func H_C3_3_denialAcrossSwitch() throws {
        let timeline = SpeakerTimeline([.init(7, 0, 1060), .init(8, 1060, 2100)])
        let denial = TimedWord(id: 2, text: "nahi", startMS: 1000, endMS: 1100)
        let matches: [Int: IdentityMatch] = [7: .existing(1), 8: .existing(2)]
        let fragment = try #require(timeline.fragments([denial]).first)
        #expect(timeline.voiceRecheck(fragment, minimumMS: 400) == .ineligible(.lacksContinuousEvidence))
        #expect(fragment.meetingDecision(using: matches).label == nil)
        let words = [TimedWord(id: 1, text: "yes", startMS: 0, endMS: 1000), denial,
                     TimedWord(id: 3, text: "today", startMS: 1100, endMS: 2100)]
        for model in [attributor, TranscriptAttributor(thresholds: .init(voiceCheckMinimumMS: 400))] {
            #expect(timeline.resolve(denial, thresholds: model.thresholds).decision.label == nil)
            let result = attribute(timeline, words, using: model)
            #expect(result.turns.map(\.wordIDs) == [["1"], ["2"], ["3"]])
            let uncertain = result.turns.first { $0.wordIDs == ["2"] }
            #expect(uncertain?.status == .unresolved && uncertain?.speakerID == nil)
            #expect(uncertain?.speakerReviewReasons.contains(.insufficientEvidence) == true)
        }
    }

    @Test("H-C3-4") func H_C3_4_joinerWithSliver() {
        let old = SpeakerTimeline([.init(1, 0, 1000), .init(2, 1000, 2000),
                                   .init(3, 2000, 3000), .init(1, 3000, 4000)])
        let window = SpeakerTimeline([.init(7, 3999, 4000), .init(7, 8000, 9200)])
        let match = window.reconcile(against: old, pass: .window(confirmedNew: []))
        #expect(match[7]?.meetingLabel == nil)
        let confirmed = window.reconcile(against: old, pass: .window(confirmedNew: [7]))
        #expect(confirmed[7] == .new(4))
        let previous = attribute(old, [.init(id: 4, text: "yes", startMS: 3000, endMS: 4000)])
        let next = attribute(window, [.init(id: 5, text: "hello", startMS: 8000, endMS: 9200)])
        let result = attributor.reconcile(next, with: previous)
        #expect(result.ambiguousLocalLabels == ["7"])
        #expect(result.transcript.turns.first?.speakerID == nil)
        #expect(result.transcript.turns.first?.speakerReviewReasons == [.ambiguousMapping])
    }

    @Test func randomMappingsRequireCleanSupport() {
        // Fixed seed. Count agreement independently from interval union and
        // the assignment matrix, including samples with simultaneous speech.
        var seed: UInt64 = 0xC3
        func draw(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int(seed >> 32) % bound
        }
        func intervals(_ offset: Int) -> [SpeakerInterval] {
            (0..<(1 + draw(8))).map { _ in
                let start = 10 * draw(160)
                return SpeakerInterval(offset + draw(4), start, start + 10 * (1 + draw(80)))
            }
        }
        func solo(_ input: [SpeakerInterval], at time: Int) -> Int? {
            let labels = Set(input.filter { $0.startMS <= time && time < $0.endMS }.map(\.label))
            return labels.count == 1 ? labels.first : nil
        }
        // All endpoints lie on a 10 ms grid. Count the longest consecutive
        // stretch of agreement directly on that grid, independently of the
        // resolver's interval operations. Exercise both sides of the fallback.
        for configured in [nil, 210, 550] as [Int?] {
            let thresholds = CoverageThresholds(voiceCheckMinimumMS: configured)
            var transfers = 0
            for _ in 0..<200 {
                let old = intervals(1)
                let next = intervals(10)
                let meeting = SpeakerTimeline(old)
                let rerun = SpeakerTimeline(next)
                for pass in [SpeakerTimeline.Pass.fullTimeline, .window(confirmedNew: [])] {
                    let matches = rerun.reconcile(against: meeting, pass: pass, thresholds: thresholds)
                    for (local, match) in matches {
                        guard case .existing(let established) = match else { continue }
                        var longest = 0
                        var current = 0
                        for time in stride(from: 0, to: 2400, by: 10) {
                            if solo(old, at: time) == established && solo(next, at: time) == local {
                                current += 10
                                longest = max(longest, current)
                            } else {
                                current = 0
                            }
                        }
                        #expect(longest >= (configured ?? 400))
                        transfers += 1
                    }
                }
            }
            #expect(transfers > 0)
        }
    }

    @Test func closeSplitHasNoClearMargin() {
        let old = SpeakerTimeline([.init(1, 0, 1000)])
        let split = SpeakerTimeline([.init(7, 0, 501), .init(8, 501, 1000)])
        let result = split.reconcile(against: old, pass: .fullTimeline)
        #expect(result[7] == .review(.ambiguousOrSplit))
        #expect(result[8] == .review(.ambiguousOrSplit))
    }
}

extension RepairRegressionTests {
    @Test("H2-C3-1") func H2_C3_1_isolatedRejectionIsNotBoundaryJitter() throws {
        let original = SpeakerTimeline([
            .init(1, 0, 1500), .init(2, 2100, 2190), .init(2, 3400, 4250)
        ])
        let rerun = SpeakerTimeline([
            .init(7, 0, 1500), .init(7, 2100, 2190), .init(8, 3400, 4250)
        ])
        let words = [
            TimedWord(id: 1, text: "ready?", startMS: 0, endMS: 1500),
            TimedWord(id: 2, text: "नहीं", startMS: 2100, endMS: 2190),
            TimedWord(id: 3, text: "later", startMS: 3400, endMS: 4250)
        ]
        for pass in [SpeakerTimeline.Pass.fullTimeline, .window(confirmedNew: [])] {
            let matches = rerun.reconcile(against: original, pass: pass)
            #expect(matches[7] == .review(.ambiguousOrSplit))
            #expect(matches[8] == .existing(2))
        }
        let previous = attribute(original, words)
        let mapped = attributor.reconcile(attribute(rerun, words), with: previous)
        let rejection = try #require(mapped.transcript.turns.first { $0.wordIDs == ["2"] })
        #expect(rejection.speakerID == nil && rejection.status == .unresolved)
        #expect(rejection.speakerReviewReasons.contains(.ambiguousMapping))
        #expect(rejection.text == "नहीं")
        #expect(mapped.transcript.turns.last?.speakerID == previous.speakerIDByLocalLabel["2"])
    }

    @Test("H2-C3-2") func H2_C3_2_shortTailCannotIdentifyJoiner() {
        let old = SpeakerTimeline([.init(1, 0, 140)])
        let new = SpeakerTimeline([.init(7, 108, 140), .init(7, 7370, 9270)])
        let matches = new.reconcile(against: old, pass: .window(confirmedNew: []))
        #expect(matches[7]?.meetingLabel == nil)
        let confirmed = new.reconcile(against: old, pass: .window(confirmedNew: [7]))
        #expect(confirmed[7] == .new(2))
        let previous = attribute(old, [.init(id: 1, text: "first", startMS: 0, endMS: 140)])
        let rerun = attribute(new, [.init(id: 2, text: "next", startMS: 7370, endMS: 9270)])
        let result = attributor.reconcile(rerun, with: previous)
        #expect(result.ambiguousLocalLabels == ["7"])
        #expect(result.transcript.turns.first?.speakerID == nil)
        #expect(result.transcript.turns.first?.speakerReviewReasons == [.ambiguousMapping])
    }

    @Test("H2-C3-3") func H2_C3_3_wordBoundariesAndCombiningMarks() throws {
        let cases: [([String], String)] = [
            (["send", "Monday"], "send Monday"),
            (["हाँ", "main", "Monday", "तक", "भेजूँगा", "।"], "हाँ main Monday तक भेजूँगा।"),
            (["yes", ",", "50", "%", "now", "?", "!", "…", "later", ":", "ok", ";", "done", "."],
             "yes, 50% now?!… later: ok; done."),
            (["यह", "भ", "ी", "है", "।"], "यह भी है।"),
            (["वह", "क्", "ष", "ेत्र", "है", "।"], "वह क्षेत्र है।"),
            (["क", "़", "हाँ", "?!"], "क़ हाँ?!"),
            (["send ", "Monday", "  तक", "।"], "send Monday  तक।")
        ]
        for (tokens, expected) in cases {
            let words = tokens.enumerated().map { i, text in
                TimedWord(id: i, text: text, startMS: i * 100, endMS: (i + 1) * 100)
            }
            let result = attribute(SpeakerTimeline([.init(1, 0, words.count * 100)]), words)
            let turn = try #require(result.turns.first)
            #expect(result.turns.count == 1)
            #expect(turn.wordIDs == words.map { String($0.id) })
            #expect(Array(turn.text.utf8) == Array(expected.utf8))
        }
    }
}

extension RepairRegressionTests {
    @Test func silenceOrOverlapBreaksContinuousSupport() {
        let previous = SpeakerTimeline([.init(1, 0, 600)])
        let split = SpeakerTimeline([.init(7, 0, 300), .init(7, 301, 600)])
        let mixed = SpeakerTimeline([.init(7, 0, 600), .init(8, 300, 301)])
        for timeline in [split, mixed] {
            for pass in [SpeakerTimeline.Pass.fullTimeline, .window(confirmedNew: [])] {
                #expect(timeline.reconcile(against: previous, pass: pass)[7]?.meetingLabel == nil)
                #expect(previous.reconcile(against: timeline, pass: pass)[1]?.meetingLabel == nil)
            }
        }
    }

    @Test func measuredMinimumGovernsBothSidesOfBoundary() {
        for (minimum, shared) in [(400, 399), (400, 400), (250, 250), (550, 500), (550, 550)] {
            let model = TranscriptAttributor(thresholds: .init(voiceCheckMinimumMS: minimum))
            let words = [TimedWord(id: 1, text: "yes", startMS: 0, endMS: shared)]
            let original = attribute(SpeakerTimeline([.init(1, 0, shared)]), words, using: model)
            let rerun = attribute(SpeakerTimeline([.init(7, 0, shared)]), words, using: model)
            let result = model.reconcile(rerun, with: original)
            let expected = shared >= minimum ? original.turns.first?.speakerID : nil
            #expect(result.transcript.turns.first?.speakerID == expected)
        }
    }

    @Test func shortSpansCannotReverseASplit() {
        let old = SpeakerTimeline([.init(1, 0, 2400)])
        let split = SpeakerTimeline([.init(7, 0, 500), .init(8, 600, 950),
                                     .init(8, 1000, 1350), .init(8, 1400, 1750)])
        let result = split.reconcile(against: old, pass: .fullTimeline)
        #expect(result[7] == .existing(1))
        #expect(result[8]?.meetingLabel == nil)
    }
}

extension RepairRegressionTests {
    @Test func shortBoundaryNeedsAContinuousNeighbour() {
        for gap in [0, 1, 99, 101] {
            let original = SpeakerTimeline([
                .init(1, 0, 1000), .init(2, 1000 + gap, 1090 + gap), .init(2, 2000, 3000)
            ])
            let rerun = SpeakerTimeline([
                .init(7, 0, 1000), .init(7, 1000 + gap, 1090 + gap), .init(8, 2000, 3000)
            ])
            let matches = rerun.reconcile(against: original, pass: .fullTimeline)
            #expect(matches[7] == (gap == 0 ? .existing(1) : .review(.ambiguousOrSplit)))
            #expect(matches[8] == .existing(2))
        }
    }

    @Test func rerunNeedsIndependentConfirmationEvenAfterMissingPass() throws {
        let original = attribute(SpeakerTimeline([.init(1, 0, 1000)]),
                                 [.init(id: 1, text: "hi", startMS: 0, endMS: 1000)])
        let next = attribute(SpeakerTimeline([.init(1, 7000, 8000)]),
                             [.init(id: 2, text: "hello", startMS: 7000, endMS: 8000)])
        let empty = attributor.reconcile(attributor.attribute(words: [], segments: []),
                                         with: original).transcript
        for previous in [original, empty] {
            let unconfirmed = attributor.reconcile(next, with: previous)
            #expect(unconfirmed.ambiguousLocalLabels == ["1"])
            #expect(unconfirmed.transcript.turns.first?.speakerID == nil)
            #expect(unconfirmed.transcript.turns.first?.speakerReviewReasons == [.ambiguousMapping])
            let confirmed = attributor.reconcile(next, with: previous, confirmedNewLocalLabels: ["1"])
            let joiner = try #require(confirmed.transcript.turns.first?.speakerID)
            #expect(!original.speakerIDs.contains(joiner))
        }
    }

    @Test func touchingChunksCanFormOneAnchorButDuplicatesCannotInflateIt() {
        let original = SpeakerTimeline([.init(1, 0, 400)])
        let continuous = SpeakerTimeline([.init(7, 200, 400), .init(7, 0, 200)])
        let repeated = SpeakerTimeline([.init(7, 0, 200), .init(7, 0, 200)])
        for pass in [SpeakerTimeline.Pass.fullTimeline, .window(confirmedNew: [])] {
            #expect(continuous.reconcile(against: original, pass: pass)[7] == .existing(1))
            #expect(repeated.reconcile(against: original, pass: pass)[7]?.meetingLabel == nil)
        }
    }
}
