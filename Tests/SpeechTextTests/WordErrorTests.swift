import Testing
import SpeechText

struct WordErrorTests {
    @Test func protectedCanonicalKeysCannotBeReachedFromOtherAliases() {
        for pair in [("Haan", "han"), ("han", "Haan"), ("do", "2"), ("2", "do")] {
            let score = WordErrorScorer.score(reference: pair.0, hypothesis: pair.1,
                                              protectedWords: ["Haan", "2"])
            #expect(score.substitutions == 1)
        }
        #expect(WordErrorScorer.score(reference: "Han", hypothesis: "HAN!", protectedWords: ["Han"]).edits == 0)
        #expect(WordErrorScorer.score(reference: "tin", hypothesis: "3").edits == 1)
    }

    @Test func frozenMapAndSpokenDenominator() {
        #expect(WordErrorScorer.version == "D2-v2")
        // V2 requires matching units. Keep both sides of the compound unitless.
        let score = WordErrorScorer.score(reference: "Haan, hoon! दस pachaas hazaar चालीस १२",
                                          hypothesis: "han हूँ 10 50,000 40 12")
        #expect(score.referenceWords == 7)
        #expect(score.rate == 0)
        #expect(WordErrorScorer.score(reference: "50000", hypothesis: "पचास हज़ार").edits == 0)
        #expect(WordErrorScorer.score(reference: "pachaas hazaar", hypothesis: "").deletions == 2)
        #expect(WordErrorScorer.score(reference: "teen lakh", hypothesis: "3,00,000").edits == 0)
        #expect(WordErrorScorer.scales["लाख"] == 100_000)
        #expect(WordErrorScorer.spellings["हूँ"] == "hoon")
        #expect(Set(WordErrorScorer.cardinals.values) == Set(0...99))
    }

    @Test func criticalKeysRemainDistinct() {
        for (reference, hypothesis) in [
            ("Nila", "Neela"), ("nahi", "nahin"), ("नहीं", "nahi"), ("nahi", "night"),
            ("Monday", "somvar"), ("सोमवार", "शुक्रवार"), ("cost", "course"),
            ("₹50,000", "₹60,000"), ("1.50", "150"), ("1:20", "12:0")
        ] {
            #expect(WordErrorScorer.score(reference: reference, hypothesis: hypothesis).substitutions == 1)
        }
        #expect(WordErrorScorer.score(reference: "Han", hypothesis: "haan", protectedWords: ["Han"]).edits == 1)
        #expect(WordErrorScorer.score(reference: "nahi", hypothesis: "").rate == 1)
    }

    @Test func punctuationCaseAndScript() {
        let result = WordErrorScorer.score(reference: "DON’T send — दोनों, अभी। Cost-sheet?",
                                           hypothesis: "don't SEND दोनों अभी cost sheet")
        #expect(result.edits == 0)
        #expect(result.referenceWords == 6)
    }

    @Test func minimumEditsWithReorderingAndEmptySides() {
        let score = WordErrorScorer.score(reference: "a b c d e f", hypothesis: "b c x e f a")
        #expect(score.substitutions == 1)
        #expect(score.deletions == 1)
        #expect(score.insertions == 1)
        #expect(score.rate == 0.5)
        let empty = WordErrorScorer.score(reference: "...", hypothesis: "two extras")
        #expect(empty.referenceWords == 0)
        #expect(empty.rate == nil)
        #expect(empty.insertions == 2)
        #expect(WordErrorScorer.score(reference: "", hypothesis: "").edits == 0)
        #expect(WordErrorScorer.score(reference: "one", hypothesis: "one two three").rate == 2)
    }

    @Test func fixedSampleRateWithoutRounding() {
        let reference = Array(repeating: "yes", count: 100).joined(separator: " ")
        let hypothesis = Array(repeating: "yes", count: 85).joined(separator: " ")
        #expect(WordErrorScorer.score(reference: reference, hypothesis: hypothesis).rate == 0.15)
    }
}
