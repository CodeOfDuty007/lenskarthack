import MeetingContract
import Testing
@testable import SpeechText

struct CaptionRenderingTests {
    private func update(_ builder: inout LiveCaptionBuilder, _ sequence: Int, _ window: Range<Int>,
                        _ tokens: [RecognizedToken]) throws -> LiveSnapshot {
        let snapshot = builder.ingest(sequence: sequence, windowStartMS: window.lowerBound,
                                      windowEndMS: window.upperBound, tokens: tokens,
                                      elapsedMS: window.upperBound, micLevel: 0)
        return try #require(snapshot)
    }

    // Compare incremental snapshots against the full token rendering, including
    // an unconfirmed first word that prevents all later text from committing.
    @Test func rollingWindowsMatchTheFullReadingByteForByte() throws {
        let text = ["Start", "अब", "e\u{301}lan", " न", "then", "कल", " (go)", "11:30"]
        for blocked in [false, true] {
            var builder = LiveCaptionBuilder(meetingID: MeetingID())
            var reference = CaptionAssembler()
            for tick in 0..<80 {
                let first = max(0, tick - 6)
                let window = (first * 500)..<((tick + 1) * 500)
                var tokens: [RecognizedToken] = []
                for index in first...tick {
                    if blocked && tick > 0 && index == 0 { continue }
                    tokens.append(word(text[index % text.count], index * 500, index * 500 + 410))
                    if index % 5 == 3 { tokens.append(untimed("।")) }
                }
                if tick % 17 == 10 { tokens = [untimed("!")] }
                if tick % 23 == 12 { tokens = [] }

                let accepted = reference.accept(sequence: tick, window: window, tokens: tokens)
                #expect(accepted)
                let snapshot = try update(&builder, tick, window, tokens)
                let stable = reading(reference.stable)
                let draft = reading(reference.draft, after: stable.last)
                #expect(snapshot.stableText.utf8.elementsEqual(stable.utf8))
                #expect(snapshot.draftText.utf8.elementsEqual(draft.utf8))
            }
            #expect(reference.stable.isEmpty == blocked)
            builder.freeze()
            #expect(builder.draftTokens == reference.words)
        }
    }

    @Test func clippedRetryCanReachBehindThePreviousDraftEdge() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let first = word("कल", 0, 100), second = word("at", 180, 250)
        let earlier = word("five", 520, 600), next = word("please", 710, 790)
        let last = word("confirm", 820, 910)
        _ = try update(&live, 1, 0..<800, [first, second, earlier, next])
        let saved = try update(&live, 2, 675..<920, [next, last])

        // Although this window starts later, the clipped token's midpoint
        // extends the alignment back into the previous draft prefix.
        let correction = word("six", 0, 740)
        let revised = try update(&live, 3, 700..<940, [correction, next, last])
        #expect(saved.draftText == "कल at five please confirm")
        #expect(revised.stableText.isEmpty)
        #expect(revised.draftText == "कल at six please confirm")
        #expect(live.draftTokens == [first, second, correction, next, last])
    }

    @Test func advancingCommitKeepsOriginalSpellingAndSeparatesPunctuationRefreshes() throws {
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        let first = word("Start", 0, 100)
        let tail = [word("अब", 180, 230), untimed("।"), word("e\u{301}lan", 300, 420)]
        _ = try update(&live, 1, 0..<150, [first])
        let saved = try update(&live, 2, 0..<450, [first] + tail)
        let committed = try update(&live, 3, 0..<470, [word("START!", 10, 130)] + tail)
        #expect(saved.stableText == "Start")
        #expect(saved.draftText.utf8.elementsEqual(" अब। e\u{301}lan".utf8))
        #expect(committed.stableText.utf8.elementsEqual("Start अब। e\u{301}lan".utf8))
        #expect(committed.draftText.isEmpty)

        for (index, mark) in ["?", "!", "!"].enumerated() {
            let snapshot = try update(&live, 4 + index, 220..<500, [untimed(mark)])
            #expect(snapshot.stableText == committed.stableText)
            #expect(snapshot.draftText == mark)
            #expect(live.draftTokens == [first] + tail + [untimed(mark)])
        }
    }
}
