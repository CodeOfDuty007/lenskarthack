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
                let start = draw(160)
                return SpeakerInterval(offset + draw(4), start, start + 1 + draw(80))
            }
        }
        func solo(_ input: [SpeakerInterval], at time: Int) -> Int? {
            let labels = Set(input.filter { $0.startMS <= time && time < $0.endMS }.map(\.label))
            return labels.count == 1 ? labels.first : nil
        }
        var transfers = 0
        for _ in 0..<200 {
            let old = intervals(1)
            let next = intervals(10)
            let meeting = SpeakerTimeline(old)
            let rerun = SpeakerTimeline(next)
            for pass in [SpeakerTimeline.Pass.fullTimeline, .window(confirmedNew: [])] {
                for (local, match) in rerun.reconcile(against: meeting, pass: pass) {
                    guard case .existing(let established) = match else { continue }
                    let support = (0..<240).filter {
                        solo(old, at: $0) == established && solo(next, at: $0) == local
                    }.count
                    #expect(support >= SpeakerTimeline.minimumCleanSupportMS)
                    transfers += 1
                }
            }
        }
        #expect(transfers > 0)
    }

    @Test func closeSplitHasNoClearMargin() {
        let old = SpeakerTimeline([.init(1, 0, 1000)])
        let split = SpeakerTimeline([.init(7, 0, 501), .init(8, 501, 1000)])
        let result = split.reconcile(against: old, pass: .fullTimeline)
        #expect(result[7] == .review(.ambiguousOrSplit))
        #expect(result[8] == .review(.ambiguousOrSplit))
    }
}
