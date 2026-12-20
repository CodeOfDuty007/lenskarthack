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

    private actor SamplesSeen {
        var starts: [Int] = []
        func mark(_ i: Int) { starts.append(i) }
    }

    @Test func ambiguousOpeningRequiresTwoIndependentMeasurements() async throws {
        let start = 432, n = Self.rate
        var pcm = [Float](repeating: 0.125, count: start + 300 * n)
        let quiet = start + 45 * n
        for i in (quiet - 1_920)..<(quiet + 1_920) { pcm[i] = 0 }
        let clip = pcm[start...], log = SamplesSeen()
        let probe: Plan.Probe = { part in
            #expect(part.count == 30 * n)
            await log.mark(part.startIndex)
            let opening = part.startIndex == start
            return .init(id: opening ? 1 : 2, confidence: opening ? 0.62 : 0.96)
        }
        for mode in WhisperLanguage.allCases where mode != .automatic {
            let cut = try await Plan.openingSplit(clip, language: mode, probe: probe)
            #expect(cut == nil)
        }
        let short = try await Plan.openingSplit(clip.dropLast(), language: .automatic, probe: probe)
        let silent = try await Plan.openingSplit([Float](repeating: 0, count: 300 * n)[...],
                                                 language: .automatic, probe: probe)
        #expect(short == nil && silent == nil)
        #expect(await log.starts.isEmpty)
        let changed = try await Plan.openingSplit(clip, language: .automatic, probe: probe)
        #expect(changed == quiet)
        let second = start + 60 * n
        #expect(await log.starts == [start, second, start + 90 * n])
        let nearTie = try await Plan.openingSplit(clip, language: .automatic) { part in
            .init(id: 2, confidence: part.startIndex == start ? 0.51 : 0.99)
        }
        #expect(nearTie == quiet)
        let strong = try await Plan.openingSplit(clip, language: .automatic) { part in
            #expect(part.startIndex == start)
            return .init(id: 0, confidence: 0.80)
        }
        #expect(strong == nil)
        for failure in 0..<6 {
            let unstable = try await Plan.openingSplit(clip, language: .automatic) { part in
                if part.startIndex == start { return .init(id: 1, confidence: 0.61) }
                if part.startIndex == second && failure == 0 { return .init(id: 1, confidence: 1) }
                if part.startIndex == second && failure == 1 { return .init(id: 2, confidence: 0.89) }
                if part.startIndex != second {
                    switch failure {
                    case 2: return .init(id: 3, confidence: 0.99)
                    case 3: return nil
                    case 4: return .init(id: 2, confidence: .nan)
                    default: return .init(id: 2, confidence: 0.8)
                    }
                }
                return .init(id: 2, confidence: 0.98)
            }
            #expect(unstable == nil)
        }
        await #expect(throws: CancellationError.self) {
            _ = try await Plan.openingSplit(clip, language: .automatic) { _ in throw CancellationError() }
        }
    }

    @Test func autoSplitRetainsPageBoundariesSampleClockAndExplicitModes() async throws {
        let n = Self.rate, limit = n * 300
        let pcm = [Float](repeating: 0.01, count: limit * 2)
        let log = Calls(), probes = SamplesSeen()
        let probe: Plan.Probe = { part in
            await probes.mark(part.startIndex)
            let ambiguous = part.startIndex == limit
            return .init(id: ambiguous ? 3 : 4, confidence: ambiguous ? 0.6 : 1)
        }
        let decode: HindiRecognition.Decode = { part, offset, mode, check in
            #expect(mode == .automatic)
            #expect(!check)
            #expect(offset == 300 + part.startIndex / 16)
            await log.mark(part.startIndex..<part.endIndex, check)
            return [Self.word("Test", offset)]
        }
        let words = try await Plan.finish(pcm, offsetMS: 300, language: .automatic, limit: limit,
                                          probe: probe, decode: decode)
        #expect(words.map(\.startMS) == [300, 300_300, 350_300])
        #expect(await log.ranges == [0..<limit, limit..<(limit + 50 * n), (limit + 50 * n)..<pcm.count])
        #expect(await probes.starts == [0, limit, limit + 60 * n, limit + 90 * n])
        let single = try await HindiRecognition.finish(pcm, offsetMS: 300, language: .automatic,
                                                       probe: { part in
            let first = part.startIndex == 0
            return .init(id: first ? 1 : 2, confidence: first ? 0.6 : 1)
        }, decode: decode)
        #expect(single.map(\.startMS) == [300, 50_300])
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

    @Test func collapsedSegmentUsesWordBoundariesWithAnAbsolutePageClock() async throws {
        let input = [Float](repeating: 0.1, count: 9 * Self.rate)
        let calls = Calls()
        let repaired = Self.word("repaired", 5_000)
        let result = try await Plan.finish(input, offsetMS: 700, language: .english, limit: 3 * Self.rate) {
            pcm, time, mode, check in
            await calls.mark(pcm.indices, check)
            #expect(mode == .english)
            if time == 3_700 {
                let coarse = RecognizedToken(text:"early", startMS:3_900,endMS:6_200,timing:.segment)
                let loop = Array(repeating: RecognizedToken(text:"loop", startMS:3_900,endMS:6_200,timing:.segment), count:32)
                return [Self.word("left",3_800),coarse] + loop + [Self.word("right",6_200)]
            }
            if time == 3_900 { return [repaired] }
            return [Self.word(time == 700 ? "first" : "last",time)]
        }
        #expect(result.map(\.text) == ["first","left","repaired","right","last"])
        #expect(result[2] == repaired)
        let ranges = await calls.ranges
        #expect(ranges == [0..<48_000,48_000..<96_000,51_200..<88_000,96_000..<144_000])
    }

    @Test func collapsedRightEdgeDoesNotBorrowTheFollowingPage() async throws {
        let input = [Float](repeating: 0.1, count: 6 * Self.rate + 9)
        let calls = Calls()
        let start = 3 * Self.rate
        let end = 6 * Self.rate + 9
        let stuck = Array(repeating: RecognizedToken(text:"same",timing:.unknown),count:32)
        let coarse = RecognizedToken(text:"unclear",startMS:3_400,endMS:6_400,timing:.segment)
        let result = try await RepetitionRecovery.recover(stuck + [coarse],samples:input,offsetMS:400,
                                                           language:.automatic,page:start..<end) { pcm,time,_,check in
            await calls.mark(pcm.indices,check)
            #expect(time == 3_400)
            return [Self.word("clear",3_600)]
        }
        #expect(result.map(\.text) == ["clear"])
        #expect(await calls.ranges == [start..<end])
    }

    @Test func anUnlocatableLoopCannotEraseTheRestOfALongMeeting() async throws {
        let page = 2 * Self.rate
        let input = [Float](repeating: 0.1, count: 3 * page)
        let calls = Calls()
        do {
            _ = try await Plan.finish(input, offsetMS: 250, language: .automatic, limit: page) { pcm,time,_,check in
                await calls.mark(pcm.indices,check)
                if time == 2_250 {
                    let loop = Array(repeating:RecognizedToken(text:"um",timing:.unknown),count:32)
                    return [Self.word("before",2_650)] + loop + [Self.word("after",2_750)]
                }
                return [Self.word(time == 250 ? "first":"last",time)]
            }
            Issue.record("The loss must still be exposed")
        } catch let error as PartialRecognitionFailure {
            #expect(error.tokens.map(\.text) == ["first","before","after","last"])
            #expect(error.missingMS == [2_250..<4_250])
        }
        #expect(await calls.ranges.count == 3)
    }

    @Test func localizedRetryFailureKeepsJustTheAffectedTime() async throws {
        let page = 2 * Self.rate
        let input = [Float](repeating: 0.1, count: 3 * page)
        do {
            _ = try await Plan.finish(input,offsetMS:300,language:.english,limit:page) { _,time,_,_ in
                if time == 2_300 {
                    let loop = Array(repeating:RecognizedToken(text:"um",timing:.unknown), count:32)
                    return [Self.word("lead",2_600)] + loop + [Self.word("tail",4_100)]
                }
                if time == 2_700 { throw SpeechFailure.recognitionFailed }
                return [Self.word("kept",time)]
            }
            Issue.record("Missing precise loss")
        } catch let error as PartialRecognitionFailure {
            #expect(error.tokens.map(\.text) == ["kept","lead","tail","kept"])
            #expect(error.missingMS == [2_700..<4_100])
        }
    }

    private actor Delivered {
        var times = [Int]()
        var text = [String]()
        func add(_ end:Int, _ paragraphs:[String]) {
            times.append(end)
            text += paragraphs
        }
    }

    @Test func fileReaderAppendsCleanSectionsAndLeavesFinalDeliveryToThePipeline() async throws {
        let rate = Self.rate, observer = Delivered()
        let input = [Float](repeating:0.12,count:6*rate)
        let fixed = try await Plan.finish(input,offsetMS:0,language:.english,limit:2*rate,
            sections:{ await observer.add($0,$1) }) { _,t,_,_ in
            if t == 0 {
                return [Self.word("before",0)] + Array(repeating:RecognizedToken(text:"loop",timing:.unknown),count:20) +
                    [Self.word("after",1_900)]
            }
            if t == 100 { return [Self.word("checked",700)] }
            return [Self.word(t == 2_000 ? "second":"final",t)]
        }
        #expect(await observer.times == [2_000,4_000])
        #expect(await observer.text == ["before checked after","second"])
        #expect(fixed.map(\.text) == ["before","checked","after","second","final"])
    }

    @Test func fileReaderNeverJoinsPagesAcrossFailure() async throws {
        let observer = Delivered()
        do {
            _ = try await Plan.finish([Float](repeating:0.12,count:8*Self.rate),offsetMS:0,
                                      language:.english,limit:2*Self.rate,sections:{ await observer.add($0,$1) }) { _,t,_,_ in
                if t == 2_000 { throw SpeechFailure.recognitionFailed }
                return [Self.word(t == 0 ? "first" : "after",t)]
            }
            Issue.record("A failed page cannot become a complete result")
        } catch let error as PartialRecognitionFailure {
            #expect(error.missingMS == [2_000..<4_000])
            #expect(error.tokens.count == 3)
        }
        #expect(await observer.times == [2_000])
        #expect(await observer.text == ["first"])
    }

    @Test func partialReaderRejectsMusicAndUnreliableReadingsAndChecksCancellation() async throws {
        let observer = Delivered()
        var reader = ImportReader({ await observer.add($0,$1) })
        let music = (0..<4).map { i in
            RecognizedToken(text:"♪",startMS:i*10_000,endMS:i*10_000+8_000,timing:.word)
        }
        var unclear = Self.word("unclear",45_000)
        unclear.uncertainWording = true
        let next = music + [unclear]
        try await reader.deliver(music,through:40_000,loss:RecognitionLoss())
        try await reader.deliver(next,through:50_000,loss:RecognitionLoss())
        try await reader.deliver(next + [Self.word("here",55_000)],through:60_000,loss:RecognitionLoss())
        #expect(await observer.text == ["here"])
        let cancelled = Task {
            try await Plan.finish([Float](repeating:0.12,count:6*Self.rate),offsetMS:0,language:.english,
                limit:2*Self.rate,sections:{ _,_ in withUnsafeCurrentTask { $0?.cancel() } }) { _,time,_,_ in
                return [Self.word("cancel",time)]
            }
        }
        do { _ = try await cancelled.value; Issue.record("Delivered cancelled text") }
        catch is CancellationError {}
    }

    @Test func mixedLanguageReaderUsesOnlyFinishedWindows() async throws {
        let observer = Delivered()
        let pcm = (0..<(Self.rate * 148)).map { Float($0 / 3_200 % 4 + 1) / 20 }
        let result = try await HindiRecognition.finish(pcm,offsetMS:0,language:.hinglish,
            sections:{ await observer.add($0,$1) }) { _,time,_,_ in [Self.word("नमस्ते",time)] }
        let times = await observer.times
        let joined = await observer.text.joined(separator:" ")
        #expect(!times.isEmpty && times == times.sorted() && Set(times).count == times.count)
        #expect(times.last ?? 0 < 148_000)
        #expect(joined.split(separator:" ").count == result.filter { ($0.startMS ?? 0) < (times.last ?? 0) }.count)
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
