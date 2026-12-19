import MeetingContract
import SpeechText
import Testing

struct WhisperTokenMergerTests {
    private typealias Piece = WhisperTokenMerger.Piece

    private func merge(_ pieces: [Piece], start: Int64 = 5, end: Int64 = 80,
                       offset: Int = 1_237, duration: Int? = nil) throws -> [RecognizedToken] {
        try WhisperTokenMerger.merge(pieces, segmentT0: start, segmentT1: end,
                                    offsetMS: offset, durationMS: duration)
    }

    @Test func subwordsLeadingSpacesAndPunctuation() throws {
        let result = try merge([(" Re", 7, 12, false), ("check", 12, 24, false), (",", -1, -1, false),
                                (" ", -1, -1, false), ("please", 25, 37, false), (" !", 38, 39, false)])
        #expect(result == [word(" Recheck,", 1_307, 1_477), word(" please !", 1_487, 1_607)])
    }

    @Test func originalMixedScriptAndWhitespaceSurvive() throws {
        let pieces: [Piece] = [("ठी", 5, 9, false), ("क", 9, 12, false), ("।", -1, -1, false),
                               ("  email", 14, 27, false), ("\tम", 30, 34, false), ("त", 34, 37, false),
                               (" करो", 40, 50, false), ("।\n", -1, -1, false)]
        let result = try merge(pieces)
        #expect(result.map(\.text) == ["ठीक।", "  email", "\tमत", " करो।\n"])
        #expect(Array(result.map(\.text).joined().utf8) == Array(pieces.map(\.text).joined().utf8))
        #expect(result.map(\.timing) == [.word, .word, .word, .word])
        #expect(result[2] == word("\tमत", 1_537, 1_607))
    }

    @Test func bytePairSplitsInsideDevanagariScalars() throws {
        let original = " क\u{093C}ल"
        let bytes = Array(original.utf8)
        for split in 2..<bytes.count {
            let result = try WhisperTokenMerger.mergeBytes([
                (Array(bytes[..<split]), 0, 4, false),
                ([0xff], 0, 500, true),
                (Array(bytes[split...]), 4, 10, false)
            ], segmentT0: 0, segmentT1: 12, offsetMS: 15)
            #expect(result == [word(original, 15, 115)])
            #expect(Array(result[0].text.utf8) == bytes)
        }
    }

    @Test func malformedUTF8FailsExplicitly() {
        #expect(throws: SpeechFailure.recognitionFailed) {
            try WhisperTokenMerger.mergeBytes([([0xe0, 0xa4], 5, 8, false)],
                                              segmentT0: 5, segmentT1: 10, offsetMS: 0)
        }
    }

    @Test func specialIDsDoNotBecomeTextOrTiming() throws {
        let controls: [Piece] = [("<|startoftranscript|>", -1, -1, true),
                                 ("<|nospeech|>", 3, 8, true), ("<|1.20|>", 120, 120, true)]
        #expect(try merge(controls).isEmpty)
        #expect(try merge([]).isEmpty)
        #expect(try merge([(" \n", 10, 15, false)]).isEmpty)
        let result = try merge(controls + [(" [term]", 8, 15, false)] + controls)
        #expect(result == [word(" [term]", 1_317, 1_387)])
    }

    @Test func missingOrInvalidConstituentUsesWholeSegment() throws {
        for (t0, t1) in [(-1, -1), (20, 20), (25, 20), (8, 9), (20, Int64.max)] as [(Int64, Int64)] {
            let result = try merge([("com", 10, 20, false), ("plete", t0, t1, false),
                                    (" next", 40, 45, false)])
            #expect(result == [RecognizedToken(text: "complete", startMS: 1_287, endMS: 2_037, timing: .segment),
                               word(" next", 1_637, 1_687)])
        }
    }

    @Test func noFakePrecisionFromOnePieceWithManyWords() throws {
        let result = try merge([(" two words", 10, 20, false), (" more", 30, 40, false)])
        #expect(result.map(\.text) == [" two", " words", " more"])
        #expect(result.map(\.timing) == [.segment, .segment, .word])
        #expect(result.map(\.startMS) == [1_287, 1_287, 1_537])
        #expect(result.map(\.endMS) == [2_037, 2_037, 1_637])
    }

    @Test func backwardSubwordTimesDoNotBecomePreciseEvenWithValidEndpoints() throws {
        let result = try merge([("un", 5, 11, false), ("fin", 11, 20, false), ("ished", 8, 24, false)])
        #expect(result == [RecognizedToken(text: "unfinished", startMS: 1_287, endMS: 2_037, timing: .segment)])
    }

    @Test func validWordTimingDoesNotRequireSegmentBounds() throws {
        let result = try merge([("go", 0, 5, false), (" now", -1, -1, false)],
                               start: -1, end: -1, offset: 81)
        #expect(result == [word("go", 81, 131), untimed(" now")])
    }

    @Test func sharedSegmentAndUnknownBounds() throws {
        let pieces: [Piece] = [("कल", -1, -1, false), (" later", -1, -1, false)]
        let segment = try merge(pieces, start: 0, end: 12, offset: 8_000)
        #expect(segment.allSatisfy { $0.timing == .segment && $0.startMS == 8_000 && $0.endMS == 8_120 })
        for invalid in [try merge(pieces, start: -1), try merge(pieces, end: 5),
                        try merge(pieces, offset: -1), try merge(pieces, offset: Int.max)] {
            #expect(invalid == [untimed("कल"), untimed(" later")])
        }
    }

    @Test func captureTailClipsDecoderPaddingWithoutExtendingAudio() throws {
        let result = try merge([("last", 7, 12, false), (" bit", 12, 18, false)],
                               start: 5, end: 20, offset: 900, duration: 113)
        #expect(result == [word("last", 970, 1_013),
                           RecognizedToken(text: " bit", startMS: 950, endMS: 1_013, timing: .segment)])
        #expect(try merge([("tail", 7, 12, false)], duration: 0) == [untimed("tail")])
    }

    @Test func missingTimeInAnIntroductionCannotJumpInFrontOfGreeting() throws {
        let source = try merge([(" Hi,", 7, 15, false), (" I'm", -1, -1, false),
                                (" Kavish.", 58, 95, false)], start: 0, end: 714, offset: 0)
        let final = FinalTextBuilder.build(final: source, drafts: source, captureDurationMS: 7_140)
        #expect(final.words.map(\.text) == ["Hi,", "I'm", "Kavish."])
        #expect(final.words.map(\.startMS) == [70, 150, 580])
        #expect(final.words.map(\.endMS) == [150, 580, 950])
        #expect(final.words.map(\.timingQuality) == [.word, .segment, .word])
        #expect(final.disputes.isEmpty)
    }

    @Test func mixedScriptFallbacksShareBoundsWithoutReordering() throws {
        let source = try merge([(" नमस्ते,", 1, 31, false), (" मैं", 45, 54, false),
                                (" अभिनव", -1, -1, false), (" हूँ.", -1, -1, false),
                                (" हमारा", -1, -1, false), (" project", 243, 260, false),
                                (" Friday", -1, -1, false), (" को", -1, -1, false)],
                               start: 0, end: 830, offset: 0)
        let final = FinalTextBuilder.build(final: source, drafts: [], captureDurationMS: 8_300)
        #expect(final.words.map(\.text) == ["नमस्ते,", "मैं", "अभिनव", "हूँ.", "हमारा", "project", "Friday", "को"])
        #expect(final.words[2...4].allSatisfy { $0.startMS == 540 && $0.endMS == 2_430 && $0.timingQuality == .segment })
        #expect(final.words[6...7].allSatisfy { $0.startMS == 2_600 && $0.endMS == 8_300 })
    }

    @Test func touchingWordTimesKeepAmbiguousWordsInPlace() throws {
        let source = try merge([(" Hi,", 7, 15, false), (" I'm", -1, -1, false),
                                (" Kavish.", 15, 95, false)], start: 0, end: 714, offset: 0)
        let final = FinalTextBuilder.build(final: source, drafts: [], captureDurationMS: 7_140)
        #expect(final.words.map(\.text) == ["Hi,", "I'm", "Kavish."])
        #expect(final.words[1].timingQuality == .unknown)
        #expect(final.words[1].startMS == nil && final.words[1].endMS == nil)
    }

    @Test func overlappingDecodesApplyTheirOriginsOnlyOnce() throws {
        let first = try merge([("start", 0, 20, false), (" अभी", 20, 50, false)],
                              start: 0, end: 50, offset: 0)
        let second = try merge([(" अभी", 0, 30, false), (" go", 30, 40, false)],
                               start: 0, end: 40, offset: 200)
        var live = LiveCaptionBuilder(meetingID: MeetingID())
        _ = live.ingest(sequence: 1, windowStartMS: 0, windowEndMS: 500,
                        tokens: first, elapsedMS: 500, micLevel: 0)
        _ = live.ingest(sequence: 2, windowStartMS: 200, windowEndMS: 600,
                        tokens: second, elapsedMS: 600, micLevel: 0)
        let expected = [word("start", 0, 200), word(" अभी", 200, 500), word(" go", 500, 600)]
        #expect(live.draftTokens == expected)
        let final = FinalTextBuilder.build(final: expected, drafts: live.draftTokens, captureDurationMS: 600)
        #expect(final.disputes.isEmpty)
        #expect(final.words.map(\.text) == ["start", "अभी", "go"])
    }
}
