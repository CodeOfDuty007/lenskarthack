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
    @Test func quietLeadInCanShiftTheSamePhraseAcrossTheWindowStart() {
        var captions = CaptionAssembler()
        let early = [word("I",90,200),word("can",210,320),word("review",600,1710),word("it",1720,2200)]
        let later = [word("I",1010,1210),word("can",1210,1350),word("review",1350,1810),
                     word("it",1840,2290),word("tomorrow",8100,8500)]
        captions.accept(sequence:1,window:0..<8000,tokens:early)
        captions.accept(sequence:2,window:1000..<9000,tokens:later)
        #expect(captions.words.map(\.text) == ["I","can","review","it","tomorrow"])
        #expect(captions.display.stable + captions.display.draft == "I can review it tomorrow")
    }

    @Test func twoOccurrencesOfAWholePhraseWithSeparateTimesStaySeparate() {
        var captions = CaptionAssembler()
        let first = [word("Please",50,200),word("check",210,360),word("again",380,650)]
        let second = [word("Please",1110,1200),word("check",1210,1360),word("again",1380,1650)]
        captions.accept(sequence:1,window:0..<8000,tokens:first)
        captions.accept(sequence:2,window:1000..<9000,tokens:second)
        #expect(captions.words == first + second)
        let correction = word("never",8400,8800)
        captions.accept(sequence:3,window:9000..<17000,tokens:[word("next",9010,9200)])
        let stale = captions.accept(sequence:2,window:1000..<9000,tokens:[correction])
        #expect(!stale)
        #expect(captions.words.map(\.text) == ["Please","check","again","Please","check","again","next"])
    }

    @Test func aTailWordCanMovePastTheWindowEndWithoutBecomingTwo() {
        var captions = CaptionAssembler()
        let at = word("at",7150,7400), first = word("noon",7790,7990), shifted = word("noon",8050,8310)
        captions.accept(sequence:1,window:0..<8000,tokens:[at,first])
        captions.accept(sequence:2,window:1000..<9000,tokens:[at,shifted])
        #expect(captions.words.map(\.text) == ["at","noon"])
        var repeated = CaptionAssembler()
        repeated.accept(sequence:1,window:0..<8000,tokens:[at,first])
        repeated.accept(sequence:2,window:1000..<9000,tokens:[at,first,shifted])
        #expect(repeated.words.map(\.text) == ["at","noon","noon"])
    }

    @Test func repeatedDensePreviewWaitsOnceWithoutConsumingSpeechEvidence() {
        var captions = CaptionAssembler()
        let early = word("start",300,460)
        let tail = ["please","tell","the","team","where","we","should","meet"]
        let phrase = tail + (0..<16).map { "word\($0)" } + tail
        let coarse = phrase.map { RecognizedToken(text:$0,startMS:2500,endMS:8400,timing:.segment) }
        let precise = phrase.enumerated().map { i,s in word(s,2450 + i*180,2550 + i*180) }
        captions.accept(sequence:1,window:0..<8000,tokens:[early])
        let held = captions.accept(sequence:2,window:1000..<9000,tokens:coarse)
        #expect(held)
        #expect(captions.words == [early])
        let duplicate = captions.accept(sequence:2,window:1000..<9000,tokens:precise)
        #expect(!duplicate)
        captions.accept(sequence:3,window:2000..<10000,tokens:coarse)
        #expect(captions.words == [early] + coarse)
        var exact = CaptionAssembler()
        exact.accept(sequence:1,window:0..<8000,tokens:[early])
        exact.accept(sequence:2,window:1000..<9000,tokens:precise)
        #expect(exact.words == [early] + precise)
    }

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
