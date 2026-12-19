import Testing
import SpeechText

struct CaptionDelayTests {
    @Test func earlyOnTimeLateAndMissed() {
        let early = CaptionDelay(phraseEndMS: 1_000, firstCorrectMS: 900)
        #expect(early.delayMS == 0)
        #expect(!early.missed)
        let exact = CaptionDelay(phraseEndMS: 1_000, firstCorrectMS: 4_000)
        #expect(exact.delayMS == 3_000)
        #expect(exact.withinThreeSeconds)
        let late = CaptionDelay(phraseEndMS: 1_000, firstCorrectMS: 4_001)
        #expect(!late.withinThreeSeconds)
        #expect(!late.missed)
        let absent = CaptionDelay(phraseEndMS: 1_000)
        #expect(absent.delayMS == nil)
        #expect(absent.missed)
        #expect(!absent.withinThreeSeconds)
    }

    @Test func laterRegressionsCannotRewriteFirstAppearance() {
        var phrase = CaptionDelay(phraseEndMS: 5_000)
        phrase.observe(atMS: 5_200, correct: false)
        phrase.observe(atMS: 5_600, correct: true)
        phrase.observe(atMS: 5_700, correct: true)
        phrase.observe(atMS: 5_800, correct: false)
        phrase.observe(atMS: 5_900, correct: false)
        phrase.observe(atMS: 9_000, correct: true)
        phrase.observe(atMS: 6_000, correct: false)
        phrase.observe(atMS: 9_100, correct: false)
        #expect(phrase.firstCorrectMS == 5_600)
        #expect(phrase.delayMS == 600)
        #expect(phrase.withinThreeSeconds)
        #expect(phrase.regressionsMS == [5_800, 9_100])
    }

    @Test func tenPreselectedPhrasesIncludingLastMinute() {
        var phrases = (0..<10).map { index in
            let end = index * 30_000 + 10_000
            return CaptionDelay(phraseEndMS: end, firstCorrectMS: end + 3_000)
        }
        #expect(CaptionDelay.passesMeeting(phrases, captureEndMS: 300_000))
        phrases[9] = CaptionDelay(phraseEndMS: 280_000)
        #expect(CaptionDelay.meetsNineOfTen(phrases))
        #expect(CaptionDelay.passesMeeting(phrases, captureEndMS: 300_000))
        #expect(!CaptionDelay.passesMeeting(phrases, captureEndMS: 320_000))
        phrases[8] = CaptionDelay(phraseEndMS: 250_000, firstCorrectMS: 253_001)
        #expect(!CaptionDelay.meetsNineOfTen(phrases))
        #expect(!CaptionDelay.meetsNineOfTen(Array(phrases.prefix(9))))
        #expect(!CaptionDelay.meetsNineOfTen([]))
    }

    @Test func incompleteAndInvalidRuns() {
        let pass = CaptionDelay(phraseEndMS: 300_000, firstCorrectMS: 300_010)
        #expect(!CaptionDelay.meetsNineOfTen(Array(repeating: pass, count: 9)))
        #expect(!CaptionDelay.meetsNineOfTen(Array(repeating: pass, count: 11)))
        #expect(!CaptionDelay.passesMeeting(Array(repeating: pass, count: 10), captureEndMS: 299_999))
        #expect(!CaptionDelay(phraseEndMS: -1, firstCorrectMS: 0).withinThreeSeconds)
        #expect(!CaptionDelay(phraseEndMS: 0, firstCorrectMS: -1).withinThreeSeconds)
    }
}
