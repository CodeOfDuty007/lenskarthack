import Testing
@testable import SpeechText

func word(_ text: String, _ start: Int, _ end: Int) -> TimedToken {
    TimedToken(text, startMS: start, endMS: end, quality: .word)
}

struct CaptionAssemblerTests {
    @Test func unknownFragmentsStayWithTheirSourceAnchors() {
        var captions = CaptionAssembler()
        let prefix = [TimedToken("जी"), word("yes", 10, 30)]
        let tail = [word("soon", 60, 90), TimedToken("please")]
        captions.accept(sequence: 1, window: 0..<100, tokens: prefix + [word("go", 30, 60)] + tail)
        captions.accept(sequence: 2, window: 30..<60, tokens: [word("leave", 30, 60)])
        #expect(captions.stable == prefix)
        #expect(captions.draft == [word("leave", 30, 60)] + tail)
    }

    @Test func overlappingRetriesReplaceOnlyCoveredSpeech() {
        var captions = CaptionAssembler()
        let first = word("go", 0, 200)
        let second = word("go", 200, 400)
        let last = word("please", 600, 700)
        captions.accept(sequence: 1, window: 0..<700, tokens: [first, second, word("soon", 400, 600), last])
        for sequence in 2...4 {
            captions.accept(sequence: sequence, window: 200..<600, tokens: [second, word("now", 410, 600)])
            #expect(captions.stable == [first])
            #expect(captions.draft == [second, word("now", 410, 600), last])
            #expect(captions.words.map(\.text) == ["go", "go", "now", "please"])
        }
        captions.accept(sequence: 5, window: 700..<900, tokens: [word("go", 700, 900)])
        #expect(captions.stable.last == last)
        #expect(captions.words.count == 5)
    }

    @Test func seamAndSharedSegmentDoNotMultiplyWords() {
        var captions = CaptionAssembler()
        let segment = ["अब", "चलो"].map { TimedToken($0, startMS: 200, endMS: 600, quality: .segment) }
        captions.accept(sequence: 0, window: 0..<600, tokens: [word("हाँ", 0, 200)] + segment)
        captions.accept(sequence: 1, window: 300..<800, tokens: segment + [word("yes", 600, 800)])
        #expect(captions.stable == [word("हाँ", 0, 200)])
        #expect(captions.draft == segment + [word("yes", 600, 800)])
        captions.accept(sequence: 2, window: 700..<900, tokens: [word("ok", 800, 900)])
        #expect(captions.words.map(\.text) == ["हाँ", "अब", "चलो", "yes", "ok"])
    }

    @Test func untimedOverlapAndDisjointRepetition() {
        var captions = CaptionAssembler()
        let a = TimedToken("here"), b = TimedToken("now")
        captions.accept(sequence: 1, window: 0..<500, tokens: [a, b])
        captions.accept(sequence: 2, window: 300..<800, tokens: [b, a])
        captions.accept(sequence: 3, window: 300..<800, tokens: [b, a])
        captions.accept(sequence: 4, window: 800..<900, tokens: [a])
        #expect(captions.words == [a, b, a, a])
        #expect(captions.words.allSatisfy { $0.startMS == nil })
    }

    @Test func staleResultsAndStopCannotOverwriteFinalTail() {
        var captions = CaptionAssembler()
        let early = word("by", 10, 80)
        captions.accept(sequence: 5, window: 0..<100, tokens: [early])
        for stale in [4, 5] {
            let accepted = captions.accept(sequence: stale, window: 0..<110, tokens: [])
            #expect(!accepted)
        }
        #expect(captions.sequence == 5)
        captions.stop()
        captions.accept(sequence: 6, window: 0..<120, tokens: [])
        #expect(captions.words == [early])
        let final = [early, word("Monday", 80, 119)]
        captions.finalize(final)
        captions.accept(sequence: 7, window: 0..<120, tokens: [early])
        captions.finalize([])
        #expect(captions.words == final)
        #expect(captions.draft.isEmpty)
        #expect(captions.isFinal)
        #expect(CaptionAssembler().words.isEmpty)
    }

    @Test func emptyAndInvalidWindows() {
        var captions = CaptionAssembler()
        captions.accept(sequence: 1, window: 0..<0, tokens: [TimedToken("noise")])
        #expect(captions.sequence == nil)
        captions.accept(sequence: 1, window: 0..<10, tokens: [word("outside", 10, 20)])
        #expect(captions.words.isEmpty)
        captions.accept(sequence: 2, window: 0..<100, tokens: [TimedToken("draft")])
        captions.finalize([])
        #expect(captions.words.isEmpty)
    }
}
