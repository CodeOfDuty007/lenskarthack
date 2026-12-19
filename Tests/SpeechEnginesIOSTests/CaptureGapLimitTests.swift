import Testing
@testable import SpeechEnginesIOS

struct CaptureGapLimitTests {
    private static let rate = 16_000

    @Test func countOnlyMissingFramesAcrossTaps() {
        var limit = CaptureGapLimit()
        let hour = 3_600 * Self.rate
        #expect(limit.allowResume(from: hour, to: hour) == true)
        #expect(limit.allowResume(from: hour, to: 2 * hour) == true)
        // Another hour of real audio consumes no gap allowance.
        var replacement = limit
        #expect(replacement.allowResume(from: 3 * hour, to: 4 * hour) == true)
        #expect(!replacement.exceeded)
        #expect(replacement.allowResume(from: 4 * hour, to: 4 * hour + Self.rate) == false)
        #expect(replacement.exceeded)
        #expect(replacement.allowResume(from: 4 * hour, to: 4 * hour) == false)
    }

    @Test func matchLedgerWholeSecondBoundary() {
        let rejected = 7_201 * Self.rate
        var single = CaptureGapLimit()
        #expect(single.allowResume(from: Self.rate, to: Self.rate + rejected) == false)
        var split = CaptureGapLimit()
        #expect(split.allowResume(from: 0, to: rejected - 1) == true)
        #expect(split.allowResume(from: rejected - 1, to: rejected) == false)
    }

    @Test func rejectCorruptClocksBeforeAddingDurations() {
        for (start, end) in [(-1, 0), (4, 3), (0, Int.max)] {
            var limit = CaptureGapLimit()
            #expect(limit.allowResume(from: start, to: end) == false)
            #expect(limit.exceeded)
        }
    }
}
