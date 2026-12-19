import MeetingContract
import Testing
@testable import SpeechText

struct ContextRecheckCacheTests {
    // Original independent scan. In particular, a change can include several
    // clauses and the first and last timestamp need not be the extrema.
    private func reference(_ change: RecognitionChange, _ draft: [RecognizedToken],
                           _ final: [RecognizedToken], capture: Range<Int>) -> Range<Int>? {
        func intervals(_ tokens: [RecognizedToken], _ range: Range<Int>) -> [Range<Int>] {
            guard !range.isEmpty else { return [] }
            var start = range.lowerBound, end = range.upperBound
            while start > 0 && !tokens[start - 1].endsClause { start -= 1 }
            while end < tokens.count && !tokens[end - 1].endsClause { end += 1 }
            return tokens[start..<end].compactMap(\.interval)
        }
        let spans = intervals(draft, change.draftRange) + intervals(final, change.finalRange)
        guard let disputed = change.audioSpan, let low = spans.map(\.lowerBound).min(),
              let high = spans.map(\.upperBound).max() else { return nil }
        return ContextRecheck.window(disputed: disputed, promise: low..<high, capture: capture)
    }

    @Test func cachedRangesMatchOriginalForMixedAndCrossingClauses() {
        let draft = [
            word("no", 300, 700), word("Friday. ", 2_000, 2_500), untimed("पहले"),
            word("नहीं", 8_900, 9_600), word("था।", 8_000, 9_000), untimed("unknown?"),
            word("next", 13_000, 14_000), word("month", 16_200, 16_500)
        ]
        let final = [
            word("Monday;", 100, 500), word("हाँ", 6_000, 6_500), untimed("अब॥"),
            word("next", 11_000, 14_000), word("week", 14_000, 14_200)
        ]
        let capture = 0..<17_000
        var readings = ContextRecheck.Readings(draft: draft, final: final)
        func ranges(_ count: Int) -> [Range<Int>] {
            (0...count).flatMap { start in (start...count).map { end in start..<end } }
        }
        for a in ranges(draft.count) {
            for b in ranges(final.count) {
                let change = RecognitionChange(kinds: [.objectWord], draftRange: a, finalRange: b,
                                               draft: Array(draft[a]), final: Array(final[b]))
                let actual = readings.window(for: change, capture: capture)
                #expect(actual == reference(change, draft, final, capture: capture))
            }
        }
    }

    @Test func cacheIsLocalToEachVisiblePreviewRun() throws {
        let draft = [word("Friday", 0, 500), word("done", 800, 1_000),
                     word("Friday", 30_000, 30_500), word("done", 30_800, 31_000)]
        let final = [word("Monday", 0, 500), draft[1], word("Tuesday", 15_000, 15_500),
                     word("Monday", 30_000, 30_500), draft[3]]
        let text = FinalTextBuilder.build(final: final, drafts: draft, captureDurationMS: 32_000,
                                          previewWindows: [0..<2_000, 29_000..<32_000], checkCancellation: {})
        try #require(text.disputes.count == 2)
        #expect(text.disputes[0].wordIDs == ["w1"])
        #expect(text.disputes[0].recheckWindow == 0..<3_000)
        #expect(text.disputes[1].wordIDs == ["w4"])
        #expect(text.disputes[1].recheckWindow == 28_000..<32_000)
    }
}
