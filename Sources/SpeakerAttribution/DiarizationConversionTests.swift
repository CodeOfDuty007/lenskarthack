// Opt in only for helper tests. Keep fixtures out of normal engine builds.
#if DEBUG && SHERPA_HELPER_TESTS && canImport(Testing)
import MeetingContract
import Testing

struct DiarizationConversionTests {
    @Test func stableOrderingOverlapAndRepeatedLabels() {
        let output = DiarizationConversion(rawSegments: [
            (1.5, 2, 8), (0.002, 1.5, 42), (0.002, 0.25, 1), (0.002, 1.5, 42)
        ], captureDurationMS: 2_000)
        #expect(output.invalidCount == 0 && output.clampedCount == 0)
        #expect(output.segments.map(\.localSpeaker) == ["42", "1", "42", "8"])
        #expect(output.segments.map(\.startMS) == [2, 2, 2, 1500])
        #expect(output.segments.map(\.endMS) == [1500, 250, 1500, 2000])
    }

    @Test func clipsBothEdgesAndCountsEachSegmentOnce() {
        let output = DiarizationConversion(rawSegments: [
            (-0.1, 0.4, 0), (0.7, 1.2, 1), (-2, 3, 2),
            (-1, 0, 3), (1, 2, 4), (2, 4, 5)
        ], captureDurationMS: 1000)
        #expect(output.invalidCount == 3 && output.clampedCount == 3)
        #expect(output.segments.map(\.startMS) == [0, 0, 700])
        #expect(output.segments.map(\.endMS) == [400, 1000, 1000])
    }

    @Test func rejectsInvalidOrCollapsedIntervals() {
        let output = DiarizationConversion(rawSegments: [
            (.nan, 1, 1), (0, .nan, 1), (-.infinity, 1, 2), (0, .infinity, 1),
            (1, 1, 0), (0.4, 0.3, 1), (0, 1, -1), (0.0001, 0.0002, 0)
        ], captureDurationMS: 1000)
        #expect(output.segments.isEmpty && output.invalidCount == 8 && output.clampedCount == 0)
    }

    @Test func hugeFiniteValuesSaturateBeforeIntegerConversion() {
        let output = DiarizationConversion(rawSegments: [
            (-Double.greatestFiniteMagnitude, .greatestFiniteMagnitude, 0),
            (.greatestFiniteMagnitude / 2, .greatestFiniteMagnitude, 1)
        ], captureDurationMS: .max)
        #expect(output.segments == [DiarizationSegment(localSpeaker: "0", startMS: 0, endMS: .max)])
        #expect(output.invalidCount == 1 && output.clampedCount == 1)
    }

    @Test func sharedEdgesStayHalfOpen() {
        let edge = Double(Float(0.3006))
        let output = DiarizationConversion(rawSegments: [(0, edge, 1), (edge, 0.4004, 2)],
                                           captureDurationMS: 500)
        #expect(output.segments.map(\.startMS) == [0, 301])
        #expect(output.segments.map(\.endMS) == [301, 400])
        let result = TranscriptAttributor().attribute(
            words: [Word(id: "a", text: "हाँ", startMS: 0, endMS: 301, timingQuality: .word)],
            segments: output.segments)
        #expect(result.turns.first?.status == .resolved && result.turns.first?.overlap == false)
    }

    @Test func emptyOrInvalidCapture() {
        for duration in [0, -1, Int.min] {
            let output = DiarizationConversion(rawSegments: [(0, 0.5, 0)], captureDurationMS: duration)
            #expect(output.invalidCount == 1 && output.segments.isEmpty)
        }
        let empty = DiarizationConversion(rawSegments: [], captureDurationMS: 1000)
        #expect(empty.invalidCount == 0 && empty.segments.isEmpty)
    }

    @Test func measuredMinimumReplacesTrialInBothDirections() throws {
        let base = CoverageThresholds(minCoverage: 0.7, minLead: 0.3)
        #expect(base.withMeasuredVoiceMinimum(ms: 0) == nil)
        #expect(base.withMeasuredVoiceMinimum(ms: -1) == nil)
        #expect(base.effectiveVoiceMinimumMS == 400)
        let segments = DiarizationConversion(rawSegments: [(0, 0.225, 1), (0.225, 0.3, 2)],
                                              captureDurationMS: 300).segments
        let word = Word(id: "x", text: "नहीं", startMS: 0, endMS: 300, timingQuality: .word)
        for minimum in [200, 300, 301, 500] {
            let measured = try #require(base.withMeasuredVoiceMinimum(ms: minimum))
            #expect(measured.minCoverage == 0.7 && measured.minLead == 0.3)
            #expect(measured.effectiveVoiceMinimumMS == minimum)
            let result = TranscriptAttributor(thresholds: measured).attribute(words: [word], segments: segments)
            #expect(result.turns.first?.status == (minimum <= 300 ? .resolved : .unresolved))
        }
    }

    @Test func sampleSelectionRequiresContinuousSoloEvidence() {
        let thresholds = CoverageThresholds(voiceCheckMinimumMS: 200)
        func select(_ segments: [(Double, Double, Int)], _ range: Range<Int> = 100..<300,
                    sampleCount: Int = 4800) -> Range<Int>? {
            let input = DiarizationConversion(rawSegments: segments, captureDurationMS: 500)
            return thresholds.cleanVoiceSamples(spanMS: range, localSpeaker: "1",
                                                segments: input.segments, sampleCount: sampleCount)
        }
        let clean = [(0.0, 0.1, 2), (0.1, 0.2, 1), (0.2, 0.3, 1), (0.3, 0.5, 2)]
        #expect(select(clean) == 1600..<4800)
        #expect(select(clean, sampleCount: 4799) == nil)
        #expect(select(clean, 101..<300) == nil)
        #expect(select(clean, -1..<300) == nil)
        #expect(select(clean, 0..<Int.max) == nil)
        #expect(select(clean + [(0.299, 0.301, 2)]) == nil)
        #expect(select([(0.1, 0.199, 1), (0.2, 0.3, 1)]) == nil)
        #expect(select([(0, 0.5, 2)]) == nil)
    }

    @Test func longerMeasuredMinimumWithholdsPreviouslyEligibleSwitch() throws {
        let ordinary = CoverageThresholds()
        let measured = try #require(ordinary.withMeasuredVoiceMinimum(ms: 550))
        let words = [Word(id: "q", text: "yes", startMS: 0, endMS: 500, timingQuality: .word)]
        let activity = DiarizationConversion(rawSegments: [(0, 0.4, 1), (0.4, 0.5, 2)],
                                             captureDurationMS: 500).segments
        let trial = TranscriptAttributor().attribute(words: words, segments: activity)
        let actual = TranscriptAttributor(thresholds: measured).attribute(words: words, segments: activity)
        #expect(trial.turns.first?.status == .resolved)
        #expect(actual.turns.first?.status == .unresolved)
        #expect(actual.turns.first?.speakerReviewReasons == [.insufficientEvidence])
        #expect(actual.turns.first?.speakerID == nil)
    }

    @Test func everyConvertedIntervalIsInsideCapture() {
        let raw = (-10...20).flatMap { start in
            (-10...20).map { end in (Double(start) / 1000, Double(end) / 1000, 7) }
        }
        for duration in 0...15 {
            let output = DiarizationConversion(rawSegments: raw, captureDurationMS: duration)
            #expect(output.segments.count + output.invalidCount == raw.count)
            #expect(output.clampedCount <= output.segments.count)
            #expect(output.segments.allSatisfy {
                $0.startMS >= 0 && $0.startMS < $0.endMS && $0.endMS <= duration
            })
            let starts = output.segments.map(\.startMS)
            #expect(starts == starts.sorted())
        }
    }
}
#endif
