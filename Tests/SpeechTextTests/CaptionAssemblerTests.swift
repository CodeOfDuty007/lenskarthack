import MeetingContract
import Testing
@testable import SpeechText

func word(_ text: String, _ start: Int, _ end: Int) -> RecognizedToken {
    RecognizedToken(text: text, startMS: start, endMS: end, timing: .word)
}

func untimed(_ text: String) -> RecognizedToken {
    RecognizedToken(text: text, timing: .unknown)
}

struct CaptionAssemblerTests {
    @Test func unknownFragmentsStayWithTheirSourceAnchors() {
        var captions = CaptionAssembler()
        let prefix = [untimed("जी"), word("yes", 10, 30)]
        let tail = [word("soon", 60, 90), untimed("please")]
        captions.accept(sequence: 1, window: 0..<100, tokens: prefix + [word("go", 30, 60)] + tail)
        captions.accept(sequence: 2, window: 30..<60, tokens: [word("leave", 30, 60)])
        // The earlier prefix is still evidence, but was heard only once.
        #expect(captions.stable.isEmpty)
        #expect(captions.draft == prefix + [word("leave", 30, 60)] + tail)
    }

    @Test func overlappingRetriesReplaceOnlyCoveredSpeech() {
        var captions = CaptionAssembler()
        let first = word("go", 0, 200)
        let second = word("go", 200, 400)
        let last = word("please", 600, 700)
        captions.accept(sequence: 1, window: 0..<700, tokens: [first, second, word("soon", 400, 600), last])
        for sequence in 2...4 {
            captions.accept(sequence: sequence, window: 200..<600, tokens: [second, word("now", 410, 600)])
            #expect(captions.stable.isEmpty)
            #expect(captions.draft == [first, second, word("now", 410, 600), last])
            #expect(captions.words.map(\.text) == ["go", "go", "now", "please"])
        }
        captions.accept(sequence: 5, window: 700..<900, tokens: [word("go", 700, 900)])
        #expect(captions.words.dropLast().last == last)
        #expect(captions.words.count == 5)
    }

    @Test func seamAndSharedSegmentDoNotMultiplyWords() {
        var captions = CaptionAssembler()
        let segment = ["अब", "चलो"].map { RecognizedToken(text: $0, startMS: 200, endMS: 600, timing: .segment) }
        captions.accept(sequence: 0, window: 0..<600, tokens: [word("हाँ", 0, 200)] + segment)
        captions.accept(sequence: 1, window: 300..<800, tokens: segment + [word("yes", 600, 800)])
        #expect(captions.stable.isEmpty)
        #expect(captions.draft == [word("हाँ", 0, 200)] + segment + [word("yes", 600, 800)])
        captions.accept(sequence: 2, window: 700..<900, tokens: [word("ok", 800, 900)])
        #expect(captions.words.map(\.text) == ["हाँ", "अब", "चलो", "yes", "ok"])
    }

    @Test func untimedOverlapAndDisjointRepetition() {
        var captions = CaptionAssembler()
        let a = untimed("here"), b = untimed("now")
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
        let result = FinalTextBuilder.build(final: final, drafts: captions.words, captureDurationMS: 120)
        captions.accept(sequence: 7, window: 0..<120, tokens: [early])
        #expect(captions.words == [early])
        #expect(result.words.map(\.text) == final.map(\.text))
        #expect(CaptionAssembler().words.isEmpty)
    }

    @Test func emptyAndInvalidWindows() {
        var captions = CaptionAssembler()
        captions.accept(sequence: 1, window: 0..<0, tokens: [untimed("noise")])
        #expect(captions.sequence == nil)
        captions.accept(sequence: 1, window: 0..<10, tokens: [word("outside", 10, 20)])
        #expect(captions.words.isEmpty)
        captions.accept(sequence: 2, window: 0..<100, tokens: [untimed("draft")])
        let result = FinalTextBuilder.build(final: [], drafts: captions.words, captureDurationMS: 100)
        #expect(result.words.isEmpty)
    }
}
