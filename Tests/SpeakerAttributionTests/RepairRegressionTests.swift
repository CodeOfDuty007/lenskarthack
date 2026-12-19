import MeetingContract
import SpeakerAttribution
import Testing

struct RepairRegressionTests {
    @Test("H2-C3-3") func H2_C3_3_wordBoundariesAndCombiningMarks() throws {
        let cases: [([String], String)] = [
            (["send", "Monday"], "send Monday"),
            (["हाँ", "main", "Monday", "तक", "भेजूँगा", "।"], "हाँ main Monday तक भेजूँगा।"),
            (["yes", ",", "50", "%", "now", "?", "!", "…", "later", ":", "ok", ";", "done", "."],
             "yes, 50% now?!… later: ok; done."),
            (["यह", "भ", "ी", "है", "।"], "यह भी है।"),
            (["वह", "क्", "ष", "ेत्र", "है", "।"], "वह क्षेत्र है।"),
            (["क", "़", "हाँ", "?!"], "क़ हाँ?!"),
            (["send ", "Monday", "  तक", "।"], "send Monday  तक।")
        ]
        for (tokens, expected) in cases {
            let words = tokens.enumerated().map { i, text in
                Word(id: String(i), text: text, startMS: i * 100, endMS: (i + 1) * 100, timingQuality: .word)
            }
            let segment = DiarizationSegment(localSpeaker: "A", startMS: 0, endMS: words.count * 100)
            let result = SimpleAttributor().attribute(words: words, segments: [segment])
            let turn = try #require(result.turns.first)
            #expect(result.turns.count == 1)
            #expect(turn.wordIDs == words.map(\.id))
            #expect(Array(turn.text.utf8) == Array(expected.utf8))
        }
    }
}
