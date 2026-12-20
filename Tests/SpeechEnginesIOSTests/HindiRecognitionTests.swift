import Testing
import MeetingContract
import SpeechPipeline
@testable import SpeechEnginesIOS

struct HindiRecognitionTests {
    private static let rate = 16_000
    private static func word(_ text: String, _ start: Int, _ end: Int) -> RecognizedToken {
        RecognizedToken(text: text, startMS: start, endMS: end, timing: .word)
    }

    @Test func windowsIncludeEverySampleAndUsePauses() throws {
        var audio = [Float](repeating: 0.1, count: 21 * Self.rate + 31)
        for i in (7 * Self.rate - 4_800)..<(7 * Self.rate + 4_800) { audio[i] = 0 }
        let analysis = try HindiRecognition(audio[...], language: .hindi)
        let windows = analysis.windows
        #expect(windows.first?.lowerBound == 0)
        #expect(windows.last?.upperBound == audio.count)
        #expect(windows.allSatisfy { !$0.isEmpty && $0.lowerBound % 320 == 0 && $0.count <= 9 * Self.rate + 319 })
        #expect(zip(windows, windows.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
        #expect(abs((windows.first?.upperBound ?? 0) - 7 * Self.rate) < 1_600)
    }

    @Test func stationaryNoiseDoesNotSuppressAQuietVoice() throws {
        var audio = [Float](repeating: 0.006, count: 2 * Self.rate)
        let noise = try HindiRecognition(audio[...], language: .hinglish)
        #expect(noise.stationaryNoise)
        for i in 500..<1_200 { audio[i] = 0.015 }
        let voiced = try HindiRecognition(audio[...], language: .hinglish)
        #expect(!voiced.stationaryNoise)
    }

    @Test func repeatedWordsAndNativeTokenRuns() {
        func words(_ text: String) -> [RecognizedToken] {
            text.split(separator: " ").map { Self.word(String($0), 0, 100) }
        }
        #expect(!HindiRecognition.repeated(words("नहीं नहीं, कल नहीं आज और आज ही")))
        #expect(HindiRecognition.repeated(words("रुक रुक, रुक रुक रुक।")))
        #expect(HindiRecognition.repeated(words("send it again send it again send it again")))
        #expect(HindiRecognition.loopingTail(32) { Int32($0 % 4) })
        #expect(!HindiRecognition.loopingTail(28) { Int32($0 % 4) })
        #expect(!HindiRecognition.loopingTail(64) { Int32($0) })
    }

    private static func pause(modulated: Bool) -> [Float] {
        var audio = [Float](repeating: 0.18, count: 6 * rate)
        for frame in 75..<225 {
            let gain: Float = modulated && frame.isMultiple(of: 2) ? 0.035 : 0.004
            for index in frame * 320..<(frame + 1) * 320 { audio[index] = gain }
        }
        return audio
    }

    private static let original = [
        word("Can", 2_000, 2_300), word("you", 2_300, 2_500), word("check?", 2_500, 3_500),
        word("All", 6_500, 6_900), word("done.", 6_900, 7_800)
    ]

    @Test func gapRecoveryPreservesOriginalWordsAndCaptureClock() async throws {
        let audio = Self.pause(modulated: true)
        let recovered = [Self.word("अभी", 3_800, 4_000), Self.word("नहीं", 4_100, 4_700),
                         Self.word("हुआ", 4_790, 5_100)]
        let result = try await HindiRecognition.finish(audio, offsetMS: 2_000, language: .hinglish) { pcm, start, mode, checking in
            if checking {
                #expect(start == 3_500)
                #expect(mode == .hindi)
                #expect(pcm.count == 3 * Self.rate)
                return recovered
            }
            return Self.original
        }
        #expect(result == Array(Self.original.prefix(3)) + recovered + Array(Self.original.suffix(2)))
    }

    @Test func rejectUnvoicedOrUnsupportedGapText() async throws {
        let quiet = try HindiRecognition(Self.pause(modulated: false)[...], language: .hinglish)
        #expect(quiet.gaps(Self.original, offsetMS: 2_000).isEmpty)
        let audio = Self.pause(modulated: true)
        for suspect in [[Self.word("अभी", 3_300, 3_500), Self.word("नहीं", 3_800, 4_000), Self.word("हुआ", 4_100, 4_300)],
                        [Self.word("No", 3_800, 4_000), Self.word("one", 4_000, 4_100), Self.word("else", 4_100, 4_300)],
                        Array(repeating: Self.word("है", 3_800, 4_000), count: 7)] {
            let result = try await HindiRecognition.finish(audio, offsetMS: 2_000, language: .hinglish) { _, _, _, checking in
                checking ? suspect : Self.original
            }
            #expect(result == Self.original)
        }
    }

    @Test func degradesToPartialWithoutLosingLaterWindows() async throws {
        let audio = [Float](repeating: 0.14, count: 6 * Self.rate)
        do {
            _ = try await HindiRecognition.finish(audio, offsetMS: 9_000, language: .hindi) { pcm, start, _, _ in
                if pcm.startIndex == 0 { throw SpeechFailure.recognitionFailed }
                #expect(start == 9_000 + pcm.startIndex / 16)
                return [Self.word("बाद", start, start + 100)]
            }
            Issue.record("An unrecovered window must mark the result partial")
        } catch let failure as PartialRecognitionFailure {
            #expect(failure.tokens.map(\.text) == ["बाद"])
            #expect(failure.missingMS.count == 1)
            #expect(failure.missingMS.first?.lowerBound == 9_000)
            #expect(failure.missingMS.first?.upperBound == failure.tokens.first?.startMS)
        }
    }

    @Test func otherLanguagesUseTheOriginalSinglePass() async throws {
        let audio = [Float](repeating: 0.005, count: 11 * Self.rate)
        for mode in [WhisperLanguage.automatic, .english, .tamil] {
            let result = try await HindiRecognition.finish(audio, offsetMS: 123, language: mode) { pcm, start, requested, checking in
                #expect(start == 123 && pcm.count == audio.count)
                #expect(mode == requested)
                #expect(!checking)
                return Self.original
            }
            #expect(result == Self.original)
        }
    }
    @Test func overlappingOrUnknownTimesCannotCreateAGap() throws {
        let plan = try HindiRecognition(Self.pause(modulated: true)[...], language: .hinglish)
        var words = Self.original
        words[4] = RecognizedToken(text: " done", startMS: 2_000, endMS: 7_800, timing: .segment)
        #expect(plan.gaps(words, offsetMS: 2_000).isEmpty)
        words[4] = RecognizedToken(text: " done", timing: .unknown)
        #expect(plan.gaps(words, offsetMS: 2_000).isEmpty)
        words[4] = Self.word("हुआ", 6_900, 7_800)
        #expect(plan.gaps(words, offsetMS: 2_000).isEmpty)
    }

    @Test func foregroundTrimKeepsQuietVoiceOnTheSourceClock() throws {
        var audio = Self.pause(modulated: true)
        for i in 24_000..<25_600 { audio[i] = 0.16 }
        for i in 25_600..<35_200 { audio[i] = 0.004 }
        let plan = try HindiRecognition(audio[...], language: .hinglish)
        let gap = try #require(plan.gaps(Self.original, offsetMS: 2_000).first)
        #expect(gap.samples.lowerBound == 35_200 - 12 * 320)
        #expect(gap.samples.upperBound == 72_000)
    }

    @Test func cancellationAndAssetErrorsAreNeverRetried() async throws {
        let audio = Self.pause(modulated: true)
        do {
            _ = try await HindiRecognition.finish(audio, offsetMS: 0, language: .hinglish) { _, _, mode, _ in
                #expect(mode == .hinglish)
                throw CancellationError()
            }
            Issue.record("Cancellation should reach the recording session")
        } catch is CancellationError {}
        do {
            _ = try await HindiRecognition.finish(audio, offsetMS: 0, language: .hinglish) { _, _, mode, _ in
                #expect(mode == .hinglish)
                throw SpeechFailure.invalidAsset(.finalRecognition)
            }
            Issue.record("A broken model is a setup error")
        } catch let error as SpeechFailure {
            #expect(error == .invalidAsset(.finalRecognition))
        }
    }

    @Test func longSilenceSkipsEveryDecode() async throws {
        let audio = [Float](repeating: 0, count: 2 * HindiRecognition.analysisLimit + 517)
        for mode in [WhisperLanguage.hindi, .hinglish] {
            let words = try await HindiRecognition.finish(audio, offsetMS: 0, language: mode) { _, _, _, _ in
                Issue.record("Silence should skip inference")
                return []
            }
            #expect(words.isEmpty)
        }
    }

    private actor Calls {
        var ranges: [Range<Int>] = []
        func append(_ range: Range<Int>) { ranges.append(range) }
    }

    @Test func longMeetingChunksCoverTheWholeRecordingExactlyOnce() async throws {
        var audio = [Float](repeating: 0.14, count: 2 * HindiRecognition.analysisLimit + 517)
        for second in stride(from: 0, to: audio.count / Self.rate, by: 2) {
            for i in second * Self.rate..<(second + 1) * Self.rate { audio[i] = 0.005 }
        }
        for mode in [WhisperLanguage.hindi, .hinglish] {
            let calls = Calls()
            let words = try await HindiRecognition.finish(audio, offsetMS: 6_000, language: mode) { pcm, start, requested, checking in
                #expect(start == 6_000 + pcm.startIndex / 16)
                #expect(requested == mode && !checking)
                await calls.append(pcm.indices)
                return [Self.word("yes", start, start + 50)]
            }
            let ranges = await calls.ranges
            #expect(words.count == ranges.count)
            #expect(ranges.first?.lowerBound == 0)
            #expect(ranges.last?.upperBound == audio.count)
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
            let maximum = mode == .hindi ? 9 * Self.rate : HindiRecognition.minute
            #expect(ranges.allSatisfy { $0.count <= maximum + 319 })
        }
    }

    @Test func invalidMixedClockCanRetryOnEitherSideOfAnActualPause() async throws {
        let duration = 18 * Self.rate + 19
        let speech = [Float](repeating: 0.12, count:duration)
        // Quiet gaps at the edges make both samples non-dense, but only
        // the first recording has a pause safe to cut through in the middle.
        for hasPause in [true,false] {
            var audio = speech
            for i in 0..<(2 * Self.rate) { audio[i] = 0 }
            if hasPause {
                for i in 9 * Self.rate-3_200..<9 * Self.rate+3_200 { audio[i] = 0 }
            }
            let calls = Calls()
            let recognized = try await HindiRecognition.finish(audio, offsetMS:1_234, language:.hinglish) { pcm, start, mode, checking in
                #expect(!checking)
                if mode == .hinglish { throw HindiRecognition.InvalidClock() }
                #expect(mode == .automatic && start == 1_234 + pcm.startIndex / 16)
                await calls.append(pcm.indices)
                return [Self.word("ok", start, start+100)]
            }
            let spans = await calls.ranges
            #expect(spans.count == (hasPause ? 2 : 1))
            #expect(recognized.count == spans.count)
            #expect(spans.first?.lowerBound == 0 && spans.last?.upperBound == duration)
            if let second = spans.dropFirst().first {
                #expect(spans.first?.upperBound == second.lowerBound)
                #expect(abs(second.lowerBound-9 * Self.rate) < 3_200)
                #expect(second.lowerBound.isMultiple(of: 16))
            }
        }
    }

    @Test func mixedTimeRecoveryKeepsOnlyEvidenceFromSuccessfulSpans() async throws {
        var samples = [Float](repeating: 0.2, count:16 * Self.rate)
        for i in 7 * Self.rate..<9 * Self.rate { samples[i] = 0 }
        let calls = Calls()
        do {
            _ = try await HindiRecognition.finish(samples, offsetMS:500, language:.hinglish) { pcm, start, mode, _ in
                if mode == .hinglish { throw HindiRecognition.InvalidClock() }
                await calls.append(pcm.indices)
                if pcm.startIndex > 0 { throw SpeechFailure.recognitionFailed }
                return [Self.word("ready", start, start+500)]
            }
            Issue.record("A failed retry cannot establish a complete meeting")
        } catch let failure as PartialRecognitionFailure {
            let spans = await calls.ranges
            #expect(spans.count == 2)
            let cut = try #require(spans.first?.upperBound)
            #expect(failure.tokens.map(\.text) == ["ready"])
            #expect(failure.missingMS == [(500 + cut / 16)..<16_500])
        }
    }

    @Test func failedMixedWindowUsesOnlyOneLanguageRetry() async throws {
        let calls = Calls()
        let audio = Self.pause(modulated: false)
        let words = try await HindiRecognition.finish(audio, offsetMS: 2_000, language: .hinglish) { pcm, _, mode, checking in
            await calls.append(pcm.indices)
            #expect(!checking)
            if mode == .hinglish { return Array(repeating: Self.word("है", 3_000, 3_100), count: 9) }
            #expect(mode == .automatic)
            return Self.original
        }
        let ranges = await calls.ranges
        #expect(ranges == [audio.indices, audio.indices])
        #expect(words == Self.original)
    }
    @Test func keepAValidPrefixWhenOnlyTheLaterRetrySucceeds() async throws {
        let audio = [Float](repeating: 0.14, count: 8 * Self.rate)
        let earlier = Self.word("पहले", 5_000, 5_300)
        let later = Self.word("बाद", 11_000, 11_200)
        do {
            _ = try await HindiRecognition.finish(audio, offsetMS: 5_000, language: .hindi) { pcm, _, _, _ in
                if pcm.count == audio.count { throw PartialRecognitionFailure(tokens: [earlier]) }
                if pcm.startIndex == 0 { throw SpeechFailure.recognitionFailed }
                return [later]
            }
            Issue.record("Keep the failed interval visible to the caller")
        } catch let failure as PartialRecognitionFailure {
            #expect(failure.tokens == [earlier, later])
            #expect(failure.missingMS.first?.lowerBound == 5_000)
            #expect((failure.missingMS.first?.upperBound ?? .max) <= 11_000)
        }
    }
    @Test func manyVoicedGapsDoNotCauseUnboundedRetries() async throws {
        let calls = Calls()
        var audio = [Float](repeating: 0.18, count: 30 * Self.rate)
        for second in stride(from: 0, to: 27, by: 3) {
            for frame in (second * 50 + 25)..<((second + 3) * 50) {
                let gain: Float = frame.isMultiple(of: 2) ? 0.035 : 0.004
                for index in frame * 320..<(frame + 1) * 320 { audio[index] = gain }
            }
        }
        let original = stride(from: 0, to: 30_000, by: 3_000).map {
            Self.word("word-\($0)", $0, $0 + 500)
        }
        let words = try await HindiRecognition.finish(audio, offsetMS: 0, language: .hinglish) { pcm, _, _, checking in
            if !checking { return original }
            await calls.append(pcm.indices)
            throw SpeechFailure.recognitionFailed
        }
        let attempts = await calls.ranges
        #expect(attempts.count == 2)
        #expect(words == original)
    }
}
