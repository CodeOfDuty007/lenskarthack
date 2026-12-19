import Testing
import MeetingContract
import SpeechPipeline
@testable import SpeechEnginesIOS

struct LongFormRecognitionTests {
    private typealias Plan = LongFormRecognition
    private static let rate = 16_000
    private static func word(_ string: String, _ start: Int) -> RecognizedToken {
        RecognizedToken(text: string, startMS: start, endMS: start + 100, timing: .word)
    }
    private actor Calls {
        var ranges: [Range<Int>] = []
        var checks: [Bool] = []
        func mark(_ span: Range<Int>, _ check: Bool) {
            ranges.append(span)
            checks.append(check)
        }
    }

    @Test func retainsNormalAndIndicSchedules() {
        let cutoff = 30 * 60 * Self.rate
        #expect(Plan.limit == 15 * 60 * Self.rate)
        #expect((120 * 60 * Self.rate + Plan.limit - 1) / Plan.limit == 8)
        for lang in WhisperLanguage.allCases {
            #expect(!Plan.isNeeded(sampleCount: cutoff, language: lang))
            #expect(Plan.isNeeded(sampleCount: cutoff + 1, language: lang) == !lang.usesHindiDecoder)
        }
    }

    @Test func allFramesAppearOnceAndLastPageIsNeverATinyTail() throws {
        let limit = 3 * Self.rate
        let audio = [Float](repeating: 0.1, count: 11 * limit + 19)
        for multiple in 1...10 {
            for delta in [-9, 0, 1, 11, 333, limit / 2] {
                let count = limit * multiple + delta
                let input = Array(audio.prefix(count))
                var cursor = 0, calls = 0
                while cursor < count {
                    let end = try Plan.nextEnd(input, from: cursor, limit: limit)
                    #expect(end > cursor && end <= count && end - cursor <= limit)
                    #expect(end == count || end.isMultiple(of: 16))
                    #expect(end - cursor > 2 * limit / 5)
                    cursor = end
                    calls += 1
                }
                #expect(cursor == count && calls == (count + limit - 1) / limit)
            }
        }
    }

    @Test func usesOriginalTimelineOnIndependentCalls() async throws {
        let rate = Self.rate
        let input = [Float](repeating: 0.08, count: 6 * rate + 7)
        let calls = Calls()
        for _ in 0..<2 {
            let result = try await Plan.finish(input, offsetMS: 800, language: .english, limit: 4 * rate) {
                pcm, time, mode, check in
                await calls.mark(pcm.indices, check)
                #expect(time == 800 + pcm.startIndex / 16)
                #expect(mode == .english)
                return [Self.word(" Ask", time), Self.word(" about", time + 220), Self.word(" Friday.", time + 560)]
            }
            #expect(result.count == 6)
        }
        let regions = await calls.ranges
        #expect(regions.count == 4)
        #expect(regions.first?.lowerBound == 0 && regions.last?.upperBound == input.count)
        #expect(regions[0].upperBound == regions[1].lowerBound)
        let flags = await calls.checks
        #expect(flags == [false, false, false, false])
    }

    @Test func skipsSilenceAndPreservesLaterSpeechAfterLoss() async throws {
        let page = Self.rate * 2
        var input = [Float](repeating: 0.06, count: 5 * page)
        for i in page..<2*page { input[i] = 0 }
        let calls = Calls()
        do {
            _ = try await Plan.finish(input, offsetMS: 0, language: .automatic, limit: page) {
                pcm, time, _, check in
                await calls.mark(pcm.indices, check)
                if time == 6_000 {
                    throw PartialRecognitionFailure(tokens: [Self.word("before", time)])
                }
                return [Self.word("one", time), Self.word("two", time + 200), Self.word("three", time + 400)]
            }
            Issue.record("A failed span must be marked incomplete")
        } catch let error as PartialRecognitionFailure {
            #expect(error.tokens.count == 10)
            #expect(error.missingMS == [6_000..<8_000])
            #expect(error.tokens[6].text == "before")
            #expect(error.tokens.last?.startMS == 8_400)
        }
        let flags = await calls.checks
        #expect(flags == [false, false, false, false])
    }

    @Test func passesThroughSetupErrorsAndCancellation() async throws {
        let pcm = [Float](repeating: 0.02, count: 4 * Self.rate)
        let limit = Self.rate * 2
        do {
            _ = try await Plan.finish(pcm, offsetMS: 0, language: .automatic, limit: limit) { _, _, _, _ in
                throw SpeechFailure.invalidAsset(.finalRecognition)
            }
            Issue.record("Missing models must propagate")
        } catch SpeechFailure.invalidAsset(.finalRecognition) {}
        let task = Task {
            try await Plan.finish(pcm, offsetMS: 0, language: .automatic, limit: limit) { _, _, _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return [Self.word("stale", 0)]
            }
        }
        do { _ = try await task.value; Issue.record("Cancelled work should not publish") }
        catch is CancellationError {}
    }

    @Test func invalidTimingAndExtremeOffsetsFailSafely() async throws {
        let speech = [Float](repeating: 0.1, count: 4 * Self.rate)
        for offset in [-1, Int.max] {
            do {
                _ = try await Plan.finish(speech, offsetMS: offset, language: .automatic) { _, _, _, _ in
                    Issue.record("Offset not validated")
                    return []
                }
                Issue.record("Invalid offset should fail")
            } catch SpeechFailure.recognitionFailed {}
        }
        #expect(throws: SpeechFailure.recognitionFailed) {
            try Plan.nextEnd(speech, from: -16, limit: 2 * Self.rate)
        }
    }
}
