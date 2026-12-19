import Testing
@testable import SpeakerAttribution

struct IdentityTests {
    // These compact timelines exercise assignment independently of the
    // production voice minimum. RepairRegressionTests checks the 400 ms
    // fallback and measured minimums against full-duration evidence.
    private let compact = CoverageThresholds(voiceCheckMinimumMS: 10)

    @Test func greedyWouldLose() {
        // Local 7 has 90 ms with 1 and 80 with 2. Local 8 only has
        // 70 ms with 1. The optimum is 80 + 70, not 90 + 0.
        let meeting = SpeakerTimeline([.init(1, 0, 160), .init(2, 160, 240)])
        let rerun = SpeakerTimeline([
            .init(7, 0, 90), .init(7, 0, 90), .init(7, 160, 240), .init(8, 90, 160)
        ])
        #expect(rerun.reconcile(against: meeting, pass: .fullTimeline, thresholds: compact)
                == [7: .existing(2), 8: .existing(1)])
    }

    @Test func renumberReturnAndLateFourth() {
        let meeting = SpeakerTimeline([
            .init(1, 0, 100), .init(3, 100, 200), .init(2, 200, 600), .init(3, 6000, 7000)
        ])
        let input: [SpeakerInterval] = [
            .init(3, 0, 100), .init(1, 100, 200), .init(2, 200, 600),
            .init(1, 6000, 7000), .init(0, 7000, 8000)
        ]
        let expected: [Int: IdentityMatch] = [3: .existing(1), 1: .existing(3), 2: .existing(2), 0: .new(4)]
        for order in [input, Array(input.reversed())] {
            #expect(SpeakerTimeline(order).reconcile(against: meeting, pass: .rerun(confirmedNew: [0]),
                                                     thresholds: compact) == expected)
        }
    }

    @Test func windowKeepsUnprovenReturnUnknown() {
        let meeting = SpeakerTimeline([.init(1, 0, 50), .init(4, 50, 100)])
        let window = SpeakerTimeline([.init(7, 70, 120), .init(8, 120, 160), .init(9, 260, 300)])
        let mapped = window.reconcile(against: meeting, reservedIDs: [2, 3],
                                      pass: .window(confirmedNew: [8]), thresholds: compact)
        #expect(mapped == [7: .existing(4), 8: .new(5), 9: .review(.noSharedEvidence)])
        #expect(mapped[9]?.meetingLabel == nil)
        let first = window.reconcile(against: SpeakerTimeline([]), pass: .window(confirmedNew: []),
                                     thresholds: compact)
        #expect(first == [7: .new(1), 8: .new(2), 9: .new(3)])
    }

    @Test func tiedGlobalOptimaProtectOnlyAffectedIdentities() {
        // Both permutations total 100. Neither row has an individual tie.
        let meeting = SpeakerTimeline([.init(1, 0, 130), .init(2, 130, 200), .init(3, 200, 250)])
        let rerun = SpeakerTimeline([
            .init(4, 0, 70), .init(4, 130, 170), .init(5, 70, 130),
            .init(5, 170, 200), .init(6, 200, 250)
        ])
        let mapped = rerun.reconcile(against: meeting, pass: .fullTimeline, thresholds: compact)
        #expect(mapped == [4: .review(.ambiguousOrSplit), 5: .review(.ambiguousOrSplit), 6: .existing(3)])
    }

    @Test func splitCannotInheritTwice() {
        let meeting = SpeakerTimeline([.init(4, 0, 100)])
        let split = SpeakerTimeline([.init(8, 0, 70), .init(9, 70, 100)])
        #expect(split.reconcile(against: meeting, pass: .fullTimeline, thresholds: compact) == [
            8: .existing(4), 9: .review(.ambiguousOrSplit)
        ])
        let tie = SpeakerTimeline([.init(8, 0, 50), .init(9, 50, 100)])
        #expect(tie.reconcile(against: meeting, pass: .fullTimeline, thresholds: compact) == [
            8: .review(.ambiguousOrSplit), 9: .review(.ambiguousOrSplit)
        ])
    }

    @Test func mixedSpeechAloneCannotTransfer() {
        let meeting = SpeakerTimeline([.init(1, 0, 100), .init(2, 10, 90)])
        let rerun = SpeakerTimeline([.init(7, 0, 100), .init(8, 10, 90)])
        #expect(rerun.reconcile(against: meeting, pass: .fullTimeline, thresholds: compact) == [
            7: .existing(1), 8: .review(.noCleanSupport)
        ])
    }

    @Test func compareWithExhaustivePartialMatchings() {
        for (rows, columns) in [(2, 3), (3, 2), (3, 3)] {
            for bits in 0..<(1 << (rows * columns)) {
                var matrix = Array(repeating: Array(repeating: 0, count: columns), count: rows)
                for i in 0..<rows {
                    for j in 0..<columns where bits & (1 << (i * columns + j)) != 0 {
                        matrix[i][j] = 1 + (i + j + bits) % 4
                    }
                }
                #expect(OverlapAssignment(matrix).uniqueColumns == exhaustive(matrix))
            }
        }
    }

    private func exhaustive(_ matrix: [[Int]]) -> [Int: Int] {
        var best = -1
        var common: [Int: Int] = [:]
        func visit(_ row: Int, _ sum: Int, _ pairs: [Int: Int]) {
            if row == matrix.count {
                if sum > best {
                    best = sum
                    common = pairs
                } else if sum == best {
                    common = common.filter { pairs[$0.key] == $0.value }
                }
                return
            }
            visit(row + 1, sum, pairs)
            for column in matrix[row].indices where !pairs.values.contains(column) && matrix[row][column] > 0 {
                var next = pairs
                next[row] = column
                visit(row + 1, sum + matrix[row][column], next)
            }
        }
        visit(0, 0, [:])
        return common
    }
}

extension IdentityTests {
    @Test func confirmedJoinerCannotDisplaceEstablishedVoice() {
        let meeting = SpeakerTimeline([.init(1, 0, 500)])
        let window = SpeakerTimeline([.init(6, 0, 200), .init(7, 150, 700)])
        let mapped = window.reconcile(against: meeting, pass: .window(confirmedNew: [7]), thresholds: compact)
        #expect(mapped == [6: .existing(1), 7: .new(2)])
    }

    @Test func ambiguousLocalLabelCannotLeakIntoMeeting() {
        let meeting = SpeakerTimeline([.init(1, 0, 100), .init(2, 100, 200)])
        let rerun = SpeakerTimeline([.init(1, 0, 200)])
        let matches = rerun.reconcile(against: meeting, pass: .fullTimeline, thresholds: compact)
        let fragment = rerun.fragments([.init(id: 1, text: "नहीं", startMS: 40, endMS: 150)])[0]
        #expect(fragment.decision == .assigned(1))
        #expect(fragment.meetingDecision(using: matches) == .unresolved([.identityReview(.ambiguousOrSplit)]))
        #expect(fragment.meetingDecision(using: [:]) == .unresolved([.identityReview(.noSharedEvidence)]))
    }

    @Test func developmentCorrectionSurvivesRerunAndUnclearDenialFailsWholeTurn() {
        let meeting = SpeakerTimeline([.init(2, 0, 900), .init(3, 900, 1200), .init(2, 1200, 2000)])
        let rerun = SpeakerTimeline([.init(3, 0, 900), .init(2, 900, 1200), .init(3, 1200, 2000)])
        let words: [TimedWord] = [
            .init(id: 1, text: "Friday tak bhej dunga.", startMS: 0, endMS: 900, segmentOnly: true),
            .init(id: 2, text: "Friday?", startMS: 900, endMS: 1200),
            .init(id: 3, text: "Friday", startMS: 1200, endMS: 1400),
            .init(id: 4, text: "nahi.", startMS: 1400, endMS: 1480),
            .init(id: 5, text: "Monday", startMS: 1480, endMS: 1700),
            .init(id: 6, text: "tak", startMS: 1700, endMS: 1800),
            .init(id: 7, text: "bhejunga.", startMS: 1800, endMS: 2000)
        ]
        let thresholds = CoverageThresholds(voiceCheckMinimumMS: 300)
        let mapped = rerun.reconcile(against: meeting, pass: .fullTimeline, thresholds: thresholds)
        let result = rerun.fragments(words)
        #expect(result.map { $0.meetingDecision(using: mapped).label } == [nil, 3, 2])
        #expect(result[0].meetingDecision(using: mapped) == .unresolved([.segmentOnly]))
        #expect(result[2].text == "Friday nahi. Monday tak bhejunga.")

        let promise: [TimedWord] = [
            .init(id: 8, text: "Friday", startMS: 0, endMS: 300),
            .init(id: 9, text: "tak", startMS: 300, endMS: 400),
            .init(id: 10, text: "bhej", startMS: 400, endMS: 650),
            .init(id: 11, text: "dunga.", startMS: 650, endMS: 900)
        ]
        let timed = rerun.fragments(promise + words.dropFirst())
        #expect(timed.map { $0.meetingDecision(using: mapped).label } == [2, 3, 2])
        #expect(timed.map(\.text) == result.map(\.text))

        let disputed = SpeakerTimeline(rerun.original + [.init(2, 1410, 1450)])
        let reviewed = disputed.reconcile(against: meeting, pass: .fullTimeline, thresholds: thresholds)
        let correction = disputed.fragments(Array(words.dropFirst(2)))
        let labels = correction.map { $0.meetingDecision(using: reviewed).label }
        #expect(labels == [2, nil, 2])
        #expect(correction.map(\.text) == ["Friday", "nahi.", "Monday tak bhejunga."])
        let score = TurnScorer(openings: [(2, 20), (3, 30)]).score([.init(20, labels)])
        #expect(score.overall == TurnRate(correct: 0, total: 1))
    }
}
