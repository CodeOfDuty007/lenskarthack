import Testing
import SpeechPipeline
import MeetingContract
@testable import SpeechEnginesIOS

struct RepetitionRecoveryTests {
    @Test func lowLikelihoodRequiresACompleteShortEnglishReading() {
        var assessment = ShortUtteranceQuality()
        assessment.add(logProbability:-3.5,count:5)
        #expect(!assessment.requiresReview(frames:200_000,wholeClip:true,english:true))
        assessment.add(logProbability:-3.5,count:5)
        #expect(assessment.requiresReview(frames:200_000,wholeClip:true,english:true))
        #expect(!assessment.requiresReview(frames:200_000,wholeClip:false,english:true))
        #expect(!assessment.requiresReview(frames:200_000,wholeClip:true,english:false))
        #expect(!assessment.requiresReview(frames:480_001,wholeClip:true,english:true))
        assessment.add(logProbability:-0.25,count:10)
        #expect(!assessment.requiresReview(frames:200_000,wholeClip:true,english:true))
    }

    private static let stuck = Array(repeating: RecognizedToken(text:"Hmm.",timing:.unknown),count:32)

    @Test func instrumentalMarkersNeedTimingAndNoOtherSpeech() {
        let markers = ["Music","¶¶","so","um","...","Thank","you."].enumerated().map { i,text in
            RecognizedToken(text:text,startMS:i * 11_000,endMS:(i+1)*11_000,timing:.word)
        }
        #expect(RepetitionRecovery.musicMarkersOnly(markers,durationMS:80_000))
        #expect(!RepetitionRecovery.musicMarkersOnly(markers,durationMS:20_000))
        let natural = markers.enumerated().map { i,word in
            RecognizedToken(text:word.text,startMS:i*500,endMS:i*500+250,timing:.word)
        }
        #expect(!RepetitionRecovery.musicMarkersOnly(natural,durationMS:80_000))
        for article in ["The", "a", "An"] {
            let stretched = RecognizedToken(text:article,startMS:78_100,endMS:89_000,timing:.word)
            #expect(RepetitionRecovery.musicMarkersOnly(markers + [stretched],durationMS:90_000))
        }
        for spoken in ["Thursday", "meet", "पाँच", "明天", "25", "the", "An"] {
            let speech = markers + [RecognizedToken(text:spoken,startMS:78_100,endMS:78_800,timing:.word)]
            #expect(!RepetitionRecovery.musicMarkersOnly(speech,durationMS:80_000))
        }
        #expect(!RepetitionRecovery.musicMarkersOnly(Self.stuck,durationMS:180_000))
    }

    @Test func keepsNormalRestartsAndRealTimedRepeats() {
        for sample in [Array(Self.stuck.prefix(7)),
                       (0..<30).map { RecognizedToken(text:"one",startMS:$0*400,endMS:$0*400+300,timing:.word) }] {
            #expect(RepetitionRecovery.invalidRuns(in:sample).isEmpty)
        }
        let phrase = (0..<5).flatMap { _ in ["thanks","for","watching"] }.map { RecognizedToken(text:$0,timing:.unknown) }
        #expect(RepetitionRecovery.invalidRuns(in:phrase) == [0..<15])
        let dense = (0..<12).map { RecognizedToken(text:"bye",startMS:40*$0,endMS:40*$0+8,timing:.word) }
        #expect(RepetitionRecovery.invalidRuns(in:dense) == [0..<12])
    }

    @Test func recoversLongPhrasesEvenWithPlausibleIndividualWordTimes() {
        for sentence in [
            ["one", "more"],
            ["we", "should", "discuss", "the", "release", "plan", "in", "more", "detail", "next", "week"]
        ] {
            let tokens = (0..<(sentence.count * 10)).map { i in
                let start = i / sentence.count * 4_000 + i % sentence.count * 310
                return RecognizedToken(text: sentence[i % sentence.count], startMS: start,
                                       endMS: start + 260, timing: .word)
            }
            #expect(RepetitionRecovery.invalidRuns(in: tokens) == [0..<tokens.count])
        }
        let ticks = (0..<90).map { i in
            RecognizedToken(text: "one", startMS: i * 1_000, endMS: i * 1_000 + 420, timing: .word)
        }
        #expect(RepetitionRecovery.invalidRuns(in: ticks).isEmpty)
        var broken = ticks
        broken[3] = RecognizedToken(text: "one", timing: .unknown)
        #expect(RepetitionRecovery.invalidRuns(in: broken) == [0..<ticks.count])
    }

    @Test func aFailureLongerThanFourMinutesRetainsEveryRepairedSliceAndTheGoodTail() async throws {
        let rate = 16_000, duration = 311
        let audio = [Float](repeating: 0.05, count: (duration + 1) * rate)
        let tail = RecognizedToken(text: "Friday.", startMS: duration * 1_000,
                                   endMS: duration * 1_000 + 700, timing: .word)
        let recovered = try await RepetitionRecovery.recover(Self.stuck + [tail], samples: audio,
                                                               offsetMS: 0, language: .automatic) { part, ms, _, _ in
            #expect(part.count <= 24 * rate)
            return [RecognizedToken(text: "spoken", startMS: ms, endMS: ms + part.count / 16, timing: .word)]
        }
        #expect(recovered.first?.startMS == 0 && recovered.last == tail)
        #expect(zip(recovered, recovered.dropFirst()).allSatisfy { $0.endMS == $1.startMS })
        #expect(recovered.count > 12)
    }

    @Test func originalContextNormallyDecodesExactlyOnce() async throws {
        let tokens = [RecognizedToken(text:"Sure", startMS:5_100,endMS:5_600,timing:.word)]
        let result = try await HindiRecognition.finish(Array(repeating:0.1,count:16_000),offsetMS:5_000,
                                                        language:.automatic) { pcm,start,lang,gap in
            #expect(start == 5_000 && pcm.count == 16_000 && lang == .automatic && !gap)
            return tokens
        }
        #expect(result == tokens)
    }

    @Test func onlyBadMiddleIsRetriedInPlace() async throws {
        let left = RecognizedToken(text:"Start",startMS:2_050,endMS:3_000,timing:.word)
        let right = RecognizedToken(text:"End",startMS:6_000,endMS:6_780,timing:.word)
        let fix = RecognizedToken(text:"Confirmed",startMS:4_700,endMS:5_400,timing:.word)
        let result = try await HindiRecognition.finish(Array(repeating:0.1,count:80_000),offsetMS:2_000,
                                                        language:.english) { pcm,start,lang,gap in
            #expect(lang == .english && !gap)
            if pcm.startIndex == 0 { return [left] + Self.stuck + [right] }
            #expect(start == 3_000 && pcm.indices == 16_000..<64_000)
            return [fix]
        }
        #expect(result == [left,fix,right])
    }

    @Test func incompleteSecondReadKeepsUnchangedNeighborsWithoutTheLoop() async throws {
        let left = RecognizedToken(text:"before",startMS:0,endMS:500,timing:.word)
        let right = RecognizedToken(text:"after",startMS:2_000,endMS:2_500,timing:.word)
        do {
            _ = try await RepetitionRecovery.recover([left] + Self.stuck + [right], samples:Array(repeating:0.2,count:48_000),
                                                     offsetMS:0,language:.automatic) { _,_,_,_ in Self.stuck }
            Issue.record("Invalid replacement was accepted")
        } catch let partial as PartialRecognitionFailure {
            #expect(partial.tokens == [left,right])
            #expect(partial.missingMS == [500..<2_000])
        }
    }

    @Test func recoverySearchesBackwardsForSilenceInsteadOfAlwaysSplittingAtTheLimit() {
        let rate = 16_000
        var speech = [Float](repeating: 0.03, count: 39 * rate + 9)
        let pause = 19 * rate
        for i in (pause-1280)..<(pause+1280) { speech[i] = 0 }
        let regions = RepetitionRecovery.slices(speech, interval: speech.indices)
        #expect(regions == [0..<pause, pause..<speech.count])
        let ordinary = RepetitionRecovery.slices(speech, interval: speech.indices, atPauses: false)
        #expect(ordinary.first?.upperBound == 24 * rate)
        let lastFrames = RepetitionRecovery.slices(speech, interval: 10 * rate..<speech.count)
        #expect(lastFrames.first?.upperBound == 34 * rate)
        #expect(lastFrames.last?.upperBound == speech.count)
    }

    @Test func combinesKnownLossesInOrderAndKeepsUncertainTimingConservative() throws {
        var loss = RecognitionLoss()
        let preserved = Array(Self.stuck.prefix(1))
        #expect(try loss.checked(preserved) == preserved)
        loss.record(3_000, 3_500)
        loss.record(500, 920)
        loss.include(PartialRecognitionFailure(tokens: preserved, missingMS: [920..<1_000, 2_500..<3_100]))
        do {
            _ = try loss.checked(preserved)
            Issue.record("A gap was lost")
        } catch let error as PartialRecognitionFailure {
            #expect(error.tokens == preserved)
            #expect(error.missingMS == [500..<1_000, 2_500..<3_500])
        }
        loss.record(3_500, 3_000)
        do {
            _ = try loss.checked(preserved)
            Issue.record("Invalid timing cannot imply complete speech")
        } catch let error as PartialRecognitionFailure {
            #expect(error.missingMS.isEmpty)
        }
        #expect(throws: SpeechFailure.recognitionFailed) { try loss.checked([]) }
    }

    @Test func successiveRunsUseRealBoundariesAndNoPadding() async throws {
        let audio = [Float](repeating:0.05,count:850_123)
        let regions = RepetitionRecovery.slices(audio, interval:32_000..<audio.count)
        #expect(regions.first?.lowerBound == 32_000 && regions.last?.upperBound == audio.count)
        #expect(regions.allSatisfy { !$0.isEmpty && $0.count <= 24*16_000 })
        #expect(zip(regions, regions.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        let good = RecognizedToken(text:"Tuesday",startMS:2_000,endMS:3_000,timing:.word)
        let repaired = try await RepetitionRecovery.recover(Self.stuck+[good]+Self.stuck, samples:Array(audio.prefix(80_000)),
                                                            offsetMS:0,language:.automatic) { pcm,at,_,_ in
            #expect(pcm.count == 32_000 && (at == 0 || at == 3_000))
            return [.init(text:"Done",startMS:at,endMS:at+500,timing:.word)]
        }
        #expect(repaired.map(\.text) == ["Done","Tuesday","Done"])
    }

    @Test func mixedLanguageLoopsAroundOneBadlyTimedCorrection() async throws {
        let words = ["One","correction","is","a","correction."]
        let broken = (0..<20).map { i in
            RecognizedToken(text:words[i % 5],startMS:(i % 5 == 4 ? i - 3 : i)*100,
                            endMS:(i+1)*100,timing:i % 5 == 4 ? .segment : .word)
        }
        let rest = broken.map { row -> RecognizedToken in
            var copy = row
            copy.startMS = row.startMS.map { $0 + 3000 }
            copy.endMS = row.endMS.map { $0 + 3000 }
            return copy
        }
        let middle = RecognizedToken(text:"But",startMS:2_000,endMS:3_000,timing:.segment)
        let repaired = try await RepetitionRecovery.recover(broken+[middle]+rest,samples:Array(repeating:0.1,count:80_000),
                                                            offsetMS:0,language:.automatic) { pcm,_,_,_ in
            #expect(pcm.count == 80_000)
            return [.init(text:"सोमवार",startMS:2000,endMS:2900,timing:.word)]
        }
        #expect(repaired.map(\.text) == ["सोमवार"])
    }

    @Test func propagatesCancellationAndAssetErrors() async throws {
        for cancel in [true,false] {
            do {
                _ = try await RepetitionRecovery.recover(Self.stuck,samples:Array(repeating:0.1,count:16_000),
                                                         offsetMS:0,language:.automatic) { _,_,_,_ in
                    if cancel { throw CancellationError() }
                    throw SpeechFailure.missingAsset(.finalRecognition)
                }
                Issue.record("Expected a terminal error")
            } catch is CancellationError { #expect(cancel) }
            catch let failure as SpeechFailure { #expect(!cancel && failure == .missingAsset(.finalRecognition)) }
        }
    }
}

struct SparseSpeechRecoveryTests {
    private static func phrase(_ text: String, from start: Int, step: Int) -> [RecognizedToken] {
        text.split(separator: " ").enumerated().map { index, text in
            let at = start + step * index
            return RecognizedToken(text: String(text), startMS: at, endMS: at + step, timing: .word)
        }
    }

    private static let left = phrase("Here is the timeline", from: 12_000, step: 500)
    private static let sparse = phrase("yes yes so so so so", from: 14_000, step: 2_000)
    private static let right = phrase("Next comes the rehearsal", from: 26_000, step: 500)
    private static let original = left + sparse + right
    private static let reread = phrase(
        "I checked the room and it has enough space for both groups so we can use it for the first round of presentations today",
        from: 14_000, step: 500
    )
    private static let retry = left + reread + right
    private static let window = 8_600..<31_400
    private static let run = 4..<10

    private static func varying(_ seconds: Int) -> [Float] {
        var samples = [Float](repeating: 0.025, count: 16_000 * seconds)
        for at in stride(from: 0, through: samples.count - 3_200, by: 6_400) {
            for i in at..<(at + 3_200) { samples[i] = 0.1 }
        }
        return samples
    }

    @Test func restoresOnlyAnchoredWordsAndMarksThemForReview() async throws {
        let audio = Self.varying(38)
        let result = try await RepetitionRecovery.recover(Self.original, samples: audio, offsetMS: 2_000,
                                                            language: .automatic, page: 64_000..<512_000) { pcm, at, mode, strict in
            #expect(pcm.indices == (6_600 * 16)..<(29_400 * 16))
            #expect(at == 8_600 && mode == .automatic && strict)
            return Self.retry
        }
        #expect(result.map(\.text) == Self.retry.map(\.text))
        #expect(Array(result.prefix(4)) == Self.left && Array(result.suffix(4)) == Self.right)
        #expect(result.filter { $0.uncertainWording == true }.count == Self.reread.count)
    }

    @Test func leavesSilenceSteadyNoiseAndOrdinarySpeechAlone() async throws {
        for level: Float in [0, 0.0001, 0.09] {
            let pcm = [Float](repeating: level, count: 34 * 16_000)
            let result = try await RepetitionRecovery.recover(Self.original, samples: pcm,
                                                               offsetMS: 0, language: .english) { _, _, _, _ in
                Issue.record("A flat signal must never trigger an extra decode")
                return Self.retry
            }
            #expect(result == Self.original)
        }
        let audio = Self.varying(34)
        for (words,mode) in [(Self.retry, WhisperLanguage.automatic), (Self.original,.hinglish),
                             (Self.original,.hindi), (Array(Self.original.dropFirst(2)),.english)] {
            let result = try await RepetitionRecovery.recover(words, samples: audio,
                                                               offsetMS: 0, language: mode) { _, _, _, _ in
                Issue.record("No reread expected for this timing, mode or missing context")
                return []
            }
            #expect(result == words)
        }
    }

    private static let extendedRight = phrase("Next comes the rehearsal", from: 49_000, step: 500)
    private static let restored = phrase((0..<70).map { "term\($0)" }.joined(separator: " "),
                                          from: 14_000, step: 500)
    private static let extendedRetry = left + restored + extendedRight
    private static func stalled(fillers: Int) -> [RecognizedToken] {
        var center = phrase("can we do it then", from: 14_000, step: 7_000)
        let filler = RecognizedToken(text: "um", timing: .unknown)
        center.insert(contentsOf: Array(repeating: filler, count: fillers), at: 3)
        return left + center + extendedRight
    }

    @Test func restoresThirtyFiveSecondsOnlyWithStrongAnchors() async throws {
        let audio = Self.varying(64)
        for fillers in 0...1 {
            let input = Self.stalled(fillers: fillers)
            let result = try await RepetitionRecovery.recover(input, samples: audio, offsetMS: 0,
                                                              language: .automatic) { frames, offset, mode, strict in
                #expect(frames.indices == 64_000..<944_000)
                #expect(offset == 4_000 && strict && mode == .automatic)
                return Self.extendedRetry
            }
            #expect(result.map(\.text) == Self.extendedRetry.map(\.text))
            #expect(Array(result.prefix(4)) == Self.left && Array(result.suffix(4)) == Self.extendedRight)
            #expect(result.indices.filter { result[$0].uncertainWording == true } == Array(4..<74))
        }
    }

    @Test func rejectsAnUncertainJoinWithoutChangingAnyOriginalWordOrTime() async throws {
        let audio = Self.varying(64)
        let input = Self.stalled(fillers: 1)
        var flagged = input
        for k in 4..<10 { flagged[k].uncertainWording = true }
        for trial in 0...2 {
            let output = try await RepetitionRecovery.recover(input, samples: audio, offsetMS: 0,
                                                              language: .english) { _, _, _, _ in
                if trial == 0 { throw SpeechFailure.recognitionFailed }
                var weak = Self.extendedRetry
                if trial == 1 { weak[1].text = "something" }
                else { weak[56].uncertainWording = true }
                return weak
            }
            #expect(output == flagged)
        }
        do {
            _ = try await RepetitionRecovery.recover(input, samples: audio, offsetMS: 0,
                                                        language: .english) { _, _, _, _ in throw CancellationError() }
            Issue.record("Never publish an extended reread after cancellation")
        } catch is CancellationError {}
    }

    @Test func skipsLongChecksOnLowPowerOrThermalPressureButStillWarns() async throws {
        let input = Self.stalled(fillers: 1)
        var flagged = input
        for k in 4..<10 { flagged[k].uncertainWording = true }
        let output = try await SparseSpeechRecovery.recover(input, samples: Self.varying(64), offsetMS: 0,
                                                            language: .automatic, page: nil,
                                                            allowExtension: { false }) { _, _, _, _ in
            Issue.record("This budget excludes long rereads")
            return []
        }
        #expect(output == flagged)
    }

    @Test func skipsAmbiguousTooLongSilentAndPageEdgeSpans() async throws {
        let silence = [Float](repeating: 0, count: 70 * 16_000)
        let audio = Self.varying(70)
        let input = Self.stalled(fillers: 1)
        let tooLong = Self.left + Self.phrase("over the time limit now", from: 14_000, step: 9_100) +
            Self.phrase("Next comes the rehearsal", from: 59_500, step: 500)
        let cases: [([RecognizedToken], [Float], WhisperLanguage, Range<Int>?)] = [
            (Self.stalled(fillers: 2), audio, .automatic, nil), (tooLong, audio, .automatic, nil),
            (input, silence, .english, nil), (input, audio, .hinglish, nil),
            (input, audio, .automatic, 0..<40_000 * 16), (input, audio, .hindi, nil)
        ]
        for (words, pcm, mode, page) in cases {
            let result = try await RepetitionRecovery.recover(words, samples: pcm, offsetMS: 0,
                                                              language: mode, page: page) { _, _, _, _ in
                Issue.record("No reread expected here")
                return []
            }
            #expect(result == words)
        }
    }

    /// A failed short reread used to return a clean-looking line even
    /// when a single word spanned nearly ten seconds of active audio.
    private static func severe(from start: Int) -> [RecognizedToken] {
        let before = phrase("Here is the timeline", from: start - 2_000, step: 500)
        var middle = phrase("we can do it then yes", from: start, step: 2_000)
        var clock = start
        for (n,duration) in [3_400, 2_100, 3_800, 2_000, 2_100, 9_600].enumerated() {
            middle[n].startMS = clock
            clock += duration
            middle[n].endMS = clock
        }
        return before + middle + phrase("Next comes the rehearsal", from: clock, step: 500)
    }

    @Test func warnsAboutSevereShortStallsOnlyInVaryingAudio() async throws {
        let input = Self.severe(from: 14_000)
        var flagged = input
        for k in 4..<10 { flagged[k].uncertainWording = true }
        let result = try await RepetitionRecovery.recover(input, samples: Self.varying(50), offsetMS: 0,
                                                          language: .automatic) { frames, at, _, strict in
            #expect(strict && at == 8_600 && frames.count == 33_800 * 16)
            throw SpeechFailure.recognitionFailed
        }
        #expect(result == flagged)
        for level: Float in [0.0, 0.07] {
            let steady = [Float](repeating: level, count: 50 * 16_000)
            let quiet = try await RepetitionRecovery.recover(input, samples: steady, offsetMS: 0,
                                                              language: .english) { _, _, _, _ in
                Issue.record("No extra read for a steady signal")
                return []
            }
            #expect(quiet == input)
        }
    }

    @Test func stillMarksStalledSpeechAfterTheReadBudgetIsSpent() async throws {
        let start = Self.original.count
        let input = Self.original + Self.severe(from: 43_000)
        var flagged = input
        for k in (start+4)..<(start+10) { flagged[k].uncertainWording = true }
        let result = try await RepetitionRecovery.recover(input, samples: Self.varying(78), offsetMS: 0,
                                                          language: .english) { _, at, _, _ in
            #expect(at == 8_600, "Only the first, milder passage should consume inference")
            return []
        }
        #expect(result == flagged)
    }

    @Test func reviewAfterALoopRepairCannotStartAnotherModelCall() async throws {
        let input = Self.severe(from: 14_000)
        let warned = try await SparseSpeechRecovery.recover(input, samples: Self.varying(50), offsetMS: 0,
                                                            language: .automatic, page: nil,
                                                            reviewOnly: true) { _, _, _, _ in
            Issue.record("The repaired transcript is for timing checks only")
            return []
        }
        #expect(warned.map(\.text) == input.map(\.text))
        #expect(warned.indices.filter { warned[$0].uncertainWording == true } == Array(4..<10))
    }

    @Test func weakEdgesMayBeDiscardedButEveryKeptWordMustPass() {
        func replace(_ tokens: [RecognizedToken]) -> [RecognizedToken]? {
            SparseSpeechRecovery.replacement(in: Self.original, run: Self.run,
                                               retry: tokens, window: Self.window)?.words
        }
        var padding = RecognizedToken(text: "noise", startMS: 10_000, endMS: 10_300, timing: .word)
        padding.uncertainWording = true
        #expect(replace([padding] + Self.retry)?.count == Self.reread.count)
        for index in [0, 4, 16, Self.retry.count - 1] {
            var weak = Self.retry
            weak[index].uncertainWording = true
            #expect(replace(weak) == nil)
        }
        var outside = Self.retry
        outside[5].startMS = 10_000
        #expect(replace(outside) == nil)
        var shared = Self.retry
        for k in 5..<12 { shared[k].timing = .segment }
        #expect(replace(shared) == nil)
        var lostAnchor = Self.retry
        lostAnchor[1].text = "different"
        #expect(replace(lostAnchor) == nil)
        #expect(replace(Self.retry + Self.right) == nil)
        #expect(replace(Self.original) == nil)
        #expect(replace(Self.left + Array(repeating: padding, count: 30) + Self.right) == nil)
    }

    @Test func sharedSegmentTimeStaysCoarseAndWithinBothBoundaries() throws {
        var reading = Self.retry
        reading[5].timing = .segment
        reading[5].startMS = 9_500
        reading[5].endMS = 16_000
        let clamped = try #require(SparseSpeechRecovery.replacement(
            in: Self.original, run: Self.run, retry: reading, window: Self.window
        ))
        #expect(clamped.words[1].timing == .segment && clamped.words[1].startMS == 14_000)
        #expect(clamped.words[1].endMS == 16_000 && clamped.words[1].uncertainWording == true)
        reading[5].endMS = 14_110
        #expect(SparseSpeechRecovery.replacement(in: Self.original, run: Self.run,
                                                  retry: reading, window: Self.window) == nil)
        reading[5].endMS = 18_000
        #expect(SparseSpeechRecovery.replacement(in: Self.original, run: Self.run,
                                                  retry: reading, window: Self.window) == nil)
    }

    @Test func failedProbeKeepsOriginalAndCancellationPropagates() async throws {
        let audio = Self.varying(34)
        let result = try await RepetitionRecovery.recover(Self.original, samples: audio, offsetMS: 0,
                                                          language: .english) { _, _, _, _ in
            throw SpeechFailure.recognitionFailed
        }
        #expect(result == Self.original)
        do {
            _ = try await RepetitionRecovery.recover(Self.original, samples: audio, offsetMS: 0,
                                                       language: .automatic) { _, _, _, _ in
                throw CancellationError()
            }
            Issue.record("A cancelled retry must not publish a transcript")
        } catch is CancellationError { }
    }
}

// A decoder can stamp an entire loop with a coarse 30-second segment
// even though its neighboring words are only a third of a second apart.
struct CollapsedLoopRecoveryTests {
    private static func line(_ text:String, _ start:Int) -> [RecognizedToken] {
        text.split(separator:" ").enumerated().map { i,word in
            RecognizedToken(text:String(word),startMS:start + i*300,endMS:start + i*300+260,timing:.word)
        }
    }
    private static let left = line("Please bring the blue folder", 12_000)
    private static let right = line("folder when we meet tomorrow.", 13_790)
    private static let run = (0..<114).map {
        RecognizedToken(text:["will","we","go","back","to","work"][$0 % 6],
                        startMS:9_000,endMS:13_600,timing:.segment)
    }
    private static let broken = left + run + right
    private static let repaired = left + Array(right.dropFirst())
    private static let region = left.count..<(left.count+run.count)

    @Test func removesOnlyVerifiedLoopAndDoubledWord() async throws {
        let audio = [Float](repeating:0.03,count:24*16_000)
        let result = try await RepetitionRecovery.recover(Self.broken,samples:audio,offsetMS:500,
                                                            language:.automatic) { pcm, at, lang, strict in
            #expect(lang == .automatic && strict && at == 5_460)
            #expect(pcm.startIndex == (at-500)*16 && pcm.count == 16_330*16)
            return Self.repaired
        }
        #expect(result.map(\.text) == Self.repaired.map(\.text))
        #expect(result.map(\.startMS) == Self.repaired.map(\.startMS))
        #expect(result.indices.filter{ result[$0].uncertainWording == true } == [4,5])
    }

    @Test func repairsOnlyTheLoopAndFlagsASeparateStall() async throws {
        var audio = [Float](repeating: 0.025, count: 50 * 16_000)
        for i in stride(from: 0, to: audio.count, by: 6_400) {
            for t in i..<(i + 3_200) { audio[t] = 0.1 }
        }
        let passage = ["we", "can", "meet", "right", "after", "lunch"].enumerated().map { i, text in
            let a = 17_000 + i * 3_000
            return RecognizedToken(text: text, startMS: a, endMS: a + (i == 5 ? 7_000 : 3_000), timing: .word)
        }
        let end = Self.line("bring the checklist too", 39_000)
        let input = Self.broken + passage + end
        let output = try await RepetitionRecovery.recover(input, samples: audio, offsetMS: 0,
                                                          language: .automatic) { _, at, _, strict in
            #expect(at == 5_460 && strict, "Only the repeated phrase needs a model call")
            return Self.repaired
        }
        #expect(output.map(\.text) == (Self.repaired + passage + end).map(\.text))
        let stall = output.dropFirst(Self.repaired.count).prefix(passage.count)
        #expect(stall.count == 6 && stall.allSatisfy { $0.uncertainWording == true })
        #expect(Array(output.suffix(4)) == end)
    }

    @Test func needsTwoUniqueMeasuredPhrasesAndNoExtraSpeech() {
        func check(_ words:[RecognizedToken], source:[RecognizedToken] = Self.broken) -> Bool {
            CollapsedLoopRecovery.boundary(source,run:Self.region,retry:words,window:5_460..<21_790) != nil
        }
        #expect(check(Self.repaired))
        #expect(check(Self.left + Self.right))
        #expect(!check(Self.repaired + Self.repaired))
        #expect(!check(Self.left + Self.line("not",13_490) + Array(Self.right.dropFirst())))
        for index in [1,4,5,8] {
            var changed = Self.repaired
            changed[index].text = "different"
            #expect(!check(changed))
            changed = Self.repaired
            changed[index].uncertainWording = true
            #expect(!check(changed))
            changed = Self.repaired
            changed[index].timing = .segment
            #expect(!check(changed))
        }
        var ambiguous = Self.broken
        ambiguous[Self.region.upperBound].text = "not"
        #expect(!check(Self.repaired,source:ambiguous))
        let later = Self.line("Please bring the blue folder when we meet tomorrow.",16_000)
        #expect(!check(later))
    }

    @Test func inconclusiveCheckKeepsUnboundedLoss() async throws {
        do {
            _ = try await RepetitionRecovery.recover(Self.broken,samples:[Float](repeating:0.1,count:24*16_000),
                                                      offsetMS:500,language:.english) { _,_,_,_ in [] }
            Issue.record("An unverified deletion reached the saved transcript")
        } catch let failure as PartialRecognitionFailure {
            #expect(failure.missingMS.isEmpty && failure.tokens == Self.left + Self.right)
        }
    }
}

struct UnlocatedSpeechRecoveryTests {
    private static let words = (0..<64).map {
        RecognizedToken(text:"word\($0)",startMS:$0*1_000+50,endMS:$0*1_000+320,timing:.word)
    }
    private actor Passes {
        var ranges:[Range<Int>] = []
        func add(_ range:Range<Int>) { ranges.append(range) }
    }

    @Test func confirmsIndependentPagesAndProtectsChangedDeadline() async throws {
        let old = PartialRecognitionFailure(tokens:Self.words)
        let input = [Float](repeating:0.1,count:64*16_000+7)
        let seen = Passes()
        let result = try await UnlocatedSpeechRecovery.recover(old,samples:input,offsetMS:0,
                                                                 language:.english) { slice, at, lang, strict in
            await seen.add(slice.indices)
            #expect(at == slice.startIndex/16 && lang == .english && !strict)
            var selected = [RecognizedToken]()
            for (i,var t) in Self.words.enumerated() where slice.indices.contains(t.startMS! * 16) {
                if i == 41 { t.text = "Friday" }
                selected.append(t)
            }
            return selected
        }
        let parts = await seen.ranges
        #expect(parts.count == 2 && parts[0].lowerBound == 0 && parts[0].upperBound == parts[1].lowerBound)
        #expect(parts.last?.upperBound == input.count)
        #expect(result[41].text == "Friday")
        #expect(result.indices.filter{ result[$0].uncertainWording == true } == [40,41,42])
    }

    @Test func removedNegationCannotLeaveUnflaggedNeighbors() throws {
        var source = Self.words
        source[14].text = "not"
        var retry = source
        retry.remove(at:14)
        let checked = try #require(try UnlocatedSpeechRecovery.checked(source,retry,within:0..<64_000))
        #expect(checked[13].uncertainWording == true && checked[14].uncertainWording == true)
        #expect(checked[16].uncertainWording != true)
        var name = source
        name[32].text = "Ravi"
        let other = try #require(try UnlocatedSpeechRecovery.checked(source,name,within:0..<64_000))
        #expect(other[32].uncertainWording == true)
    }

    @Test func lowAgreementOrALostPassageCannotReplaceOriginal() throws {
        let source = Self.words
        let different = source.map { t in
            RecognizedToken(text:"other",startMS:t.startMS,endMS:t.endMS,timing:.word)
        }
        #expect(try UnlocatedSpeechRecovery.checked(source,different,within:0..<64_000) == nil)
        #expect(try UnlocatedSpeechRecovery.checked(source,Array(source.reversed()),within:0..<64_000) == nil)
        let distant = source.map { t in
            RecognizedToken(text:t.text,startMS:t.startMS!+4_000,endMS:t.endMS!+4_000,timing:.word)
        }
        #expect(try UnlocatedSpeechRecovery.checked(source,distant,within:0..<68_000) == nil)
        let prefix = (0..<200).map {
            RecognizedToken(text:"w\($0)",startMS:$0*100,endMS:$0*100+80,timing:.word)
        }
        let late = source.filter{ $0.startMS! >= 30_000 && $0.startMS! < 59_000 }
        #expect(try UnlocatedSpeechRecovery.checked(prefix+late,prefix,within:0..<64_000) == nil)
    }

    @Test func recheckRequiresLongUnboundedAndTimedOrdinarySpeech() async throws {
        let cases:[(PartialRecognitionFailure,WhisperLanguage,Int)] = [
            (.init(tokens:Self.words,missingMS:[3_000..<4_000]),.automatic,64),
            (.init(tokens:Self.words),.hinglish,64),
            (.init(tokens:Self.words),.automatic,59),
            (.init(tokens:Array(Self.words.prefix(16))),.english,64),
            (.init(tokens:Array(repeating:.init(text:"unknown",timing:.unknown),count:100)),.english,64)
        ]
        for (old,language,seconds) in cases {
            do {
                _ = try await UnlocatedSpeechRecovery.recover(old,samples:Array(repeating:0.03,count:seconds*16_000),
                                                              offsetMS:0,language:language) { _,_,_,_ in
                    Issue.record("Unexpected retry")
                    return []
                }
                Issue.record("Unexpected completion")
            } catch let failure as PartialRecognitionFailure {
                #expect(failure.tokens == old.tokens && failure.missingMS == old.missingMS)
            }
        }
    }

    @Test func abortAndOriginalPartialSurviveRetryErrors() async throws {
        let old = PartialRecognitionFailure(tokens:Self.words)
        let input = [Float](repeating:0.05,count:64*16_000)
        let calls = Passes()
        do {
            _ = try await UnlocatedSpeechRecovery.recover(old,samples:input,offsetMS:0,
                                                          language:.automatic) { part,_,_,_ in
                await calls.add(part.indices)
                throw PartialRecognitionFailure(tokens:Array(Self.words.prefix(10)))
            }
            Issue.record("A second failure should never replace the original")
        } catch let partial as PartialRecognitionFailure {
            #expect(partial.tokens == Self.words && partial.missingMS.isEmpty)
            #expect(await calls.ranges.count == 1)
        }
        await #expect(throws:CancellationError.self) {
            try await UnlocatedSpeechRecovery.recover(old,samples:input,offsetMS:0,language:.automatic) { _,_,_,_ in
                throw CancellationError()
            }
        }
        await #expect(throws:SpeechFailure.invalidAsset(.finalRecognition)) {
            try await UnlocatedSpeechRecovery.recover(old,samples:input,offsetMS:0,language:.automatic) { _,_,_,_ in
                throw SpeechFailure.invalidAsset(.finalRecognition)
            }
        }
    }
}
