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
