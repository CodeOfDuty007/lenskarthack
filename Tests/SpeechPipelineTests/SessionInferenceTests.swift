import Foundation
import MeetingContract
@testable import SpeechPipeline
import Testing

/// No native SDK or microphone is required to observe factory order and lifetime.
private final class ModelEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events = [String]()
    var log: [String] { lock.withLock { events } }
    func add(_ event: String) { lock.withLock { events.append(event) } }
}

/// Keep a native call alive after cancellation without relying on a timer.
private actor SuspendedPreview {
    private let (entered, signal) = AsyncStream<Void>.makeStream()
    private var continuation: CheckedContinuation<Void, Never>?

    func pause() async {
        await withCheckedContinuation {
            continuation = $0
            signal.yield(())
        }
    }

    func untilEntered() async {
        var iterator = entered.makeAsyncIterator()
        _ = await iterator.next()
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }
}

private final class MockDecoder: Sendable, LiveRecognizer, FinalRecognizer, VoiceAnalyzingDiarizer {
    let events: ModelEvents, label: String
    let pauses: [Int: SuspendedPreview]
    init(_ label: String, _ events: ModelEvents, pauses: [Int: SuspendedPreview] = [:]) {
        self.events = events
        self.label = label
        self.pauses = pauses
        events.add("create " + label)
    }
    deinit { events.add("release " + label) }
    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        events.add("preview \(windowStartMS)")
        if let pause = pauses[windowStartMS] {
            await pause.pause()
            events.add("return \(windowStartMS)")
            try Task.checkCancellation()
        }
        return []
    }
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        events.add("final \(startMS)")
        return []
    }
    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        events.add("diarize")
        return []
    }
    func analyzeVoices(meetingID: MeetingID, samples: [Float], turns: [Turn], segments: [DiarizationSegment]) async {
        events.add("match")
    }
}

@Suite struct SessionInferenceTests {
    private func models(_ audit: ModelEvents, shared: Bool, pauses: [Int: SuspendedPreview]) -> SessionInference {
        let live: SessionInference.LiveFactory = { MockDecoder("live", audit, pauses: pauses) }
        return SessionInference(preview: shared ? nil : live,
                                final: { MockDecoder("final", audit, pauses: pauses) },
                                speaker: { MockDecoder("speaker", audit) })
    }

    @Test(arguments: [false, true])
    func stopReusesSharedModelWhileHiddenPreviewsDrain(reentered: Bool) async throws {
        let audit = ModelEvents(), first = SuspendedPreview(), second = SuspendedPreview()
        let session = models(audit, shared: true, pauses: [0: first, 1000: second])
        let old = Task { try await session.recognize(samples: [0.1], windowStartMS: 0) }
        await first.untilEntered()
        old.cancel()
        await session.releasePreview()
        if reentered {
            let newer = Task { try await session.recognize(samples: [0.2], windowStartMS: 1000) }
            await second.untilEntered()
            newer.cancel()
            await session.releasePreview()
            await second.resume()
            await #expect(throws: CancellationError.self) { try await newer.value }
        }
        // The older decoder call is still blocked. Stop must be able to
        // take ownership immediately without constructing a second model.
        _ = try await session.recognize(samples: [0.1, 0.2], startMS: 0)
        #expect(audit.log.filter { $0 == "create final" }.count == 1)
        #expect(audit.log.last == "final 0")
        await first.resume()
        await #expect(throws: CancellationError.self) { try await old.value }
        #expect(audit.log.filter { $0 == "release final" }.count == 1)
    }

    @Test(arguments: [false, true])
    func visibleDemandReclaimsPreviewBeforeOldCallReturns(shared: Bool) async throws {
        let audit = ModelEvents(), gate = SuspendedPreview()
        let session = models(audit, shared: shared, pauses: [0: gate])
        let old = Task { try await session.recognize(samples: [0.1], windowStartMS: 0) }
        await gate.untilEntered()
        old.cancel()
        await session.releasePreview()
        _ = try await session.recognize(samples: [0.2], windowStartMS: 1000)
        await gate.resume()
        await #expect(throws: CancellationError.self) { try await old.value }
        _ = try await session.recognize(samples: [0.3], windowStartMS: 2000)
        let name = shared ? "final" : "live"
        #expect(audit.log == ["create " + name, "preview 0", "preview 1000", "return 0", "preview 2000"])
        await session.releasePreview()
        #expect(audit.log.last == "release " + name)
    }

    @Test(arguments: [false, true])
    func hiddenPreviewReleasesAfterCancelledCallExits(shared: Bool) async {
        let audit = ModelEvents(), gate = SuspendedPreview()
        let session = models(audit, shared: shared, pauses: [0: gate])
        let old = Task { try await session.recognize(samples: [0.1], windowStartMS: 0) }
        await gate.untilEntered()
        old.cancel()
        await session.releasePreview()
        await session.releasePreview()
        await gate.resume()
        await #expect(throws: CancellationError.self) { try await old.value }
        let name = shared ? "final" : "live"
        #expect(audit.log == ["create " + name, "preview 0", "return 0", "release " + name])
    }
}

@Test(arguments: [false, true])
func hiddenPreviewReleasesBothKindsOfDecoderAndReloadsOnlyOnDemand(shared: Bool) async throws {
    let audit = ModelEvents()
    let live: SessionInference.LiveFactory = { MockDecoder("live", audit) }
    let session = SessionInference(preview: shared ? nil : live,
                                   final: { MockDecoder("final", audit) },
                                   speaker: { MockDecoder("speaker", audit) })
    let name = shared ? "final" : "live"
    _ = try await session.recognize(samples: [0.1], windowStartMS: 0)
    await session.releasePreview()
    await session.releasePreview()
    #expect(audit.log == ["create " + name,"preview 0","release " + name])
    _ = try await session.recognize(samples: [0.2], windowStartMS: 4000)
    _ = try await session.recognize(samples: [0.1,0.2], startMS: 0)
    #expect(audit.log.filter { $0 == "create " + name }.count == 2)
    #expect(audit.log.last == "release final")
}

@Test(arguments: [false, true])
func phaseSpecificModelLifetimes(shared: Bool) async throws {
    let audit = ModelEvents()
    let preview: SessionInference.LiveFactory = { MockDecoder("small", audit) }
    let session = SessionInference(preview: shared ? nil : preview,
                                   final: { MockDecoder("large", audit) },
                                   speaker: { MockDecoder("speaker", audit) })
    #expect(audit.log.isEmpty)
    _ = try await session.recognize(samples: [0.5], windowStartMS: 0)
    _ = try await session.recognize(samples: [0.5], windowStartMS: 1000)
    var expected = [shared ? "create large" : "create small", "preview 0", "preview 1000"]
    #expect(audit.log == expected)
    _ = try await session.recognize(samples: [0.5], startMS: 0)
    if !shared { expected += ["release small", "create large"] }
    expected += ["final 0", "release large"]
    #expect(audit.log == expected)
    _ = try await session.diarize(samples: [0.5], mode: .automatic)
    await session.analyzeVoices(meetingID: .init(rawValue: "one"), samples: [], turns: [], segments: [])
    expected += ["create speaker", "diarize", "match", "release speaker"]
    await #expect(throws: CancellationError.self) {
        _ = try await session.recognize(samples: [0.2], windowStartMS: 2_000)
    }
    #expect(audit.log == expected)
}

@Test func importsSkipPreviewAndSilenceSkipsDiarization() async throws {
    let audit = ModelEvents()
    let session = SessionInference(preview: { MockDecoder("small", audit) },
                                   final: { MockDecoder("large", audit) },
                                   speaker: { MockDecoder("speaker", audit) })
    let request = SessionStart(meetingID: .init(rawValue: "import"), localStart: Date(),
                               timeZoneID: "UTC", configurationID: "import")
    _ = await ImportedSpeech.transcribe(request, samples: [Float](repeating: 0, count: 16_000),
                                         final: session, diarizer: session)
    #expect(audit.log.isEmpty)
}

@Test func previewInitializationFailureDoesNotSpinOrBlockFinal() async throws {
    let audit = ModelEvents()
    let session = SessionInference(preview: {
        audit.add("failed")
        throw SpeechFailure.invalidAsset(.liveRecognition)
    }, final: { MockDecoder("large", audit) }, speaker: { MockDecoder("speaker", audit) })
    for step in 0..<10 {
        await #expect(throws: SpeechFailure.self) {
            _ = try await session.recognize(samples: [0.2], windowStartMS: step * 1_000)
        }
    }
    _ = try await session.recognize(samples: [0.5], startMS: 0)
    #expect(audit.log == ["failed", "create large", "final 0", "release large"])
}

@Test func onlyDigitalSilenceSkipsAColdPreview() async throws {
    let audit = ModelEvents()
    let session = SessionInference(preview: { MockDecoder("small", audit) },
                                   final: { MockDecoder("large", audit) },
                                   speaker: { MockDecoder("speaker", audit) })
    let muted = try await session.recognize(samples: [0,0,-0.0], windowStartMS: 0)
    #expect(muted.isEmpty && audit.log.isEmpty)
    _ = try await session.recognize(samples: [0,0,0.00001], windowStartMS: 1_000)
    #expect(audit.log == ["create small", "preview 1000"])
    _ = try await session.recognize(samples: [0,0,0.00001], startMS: 0)
    #expect(audit.log.contains("final 0"))
}

@Test func progressIsPerPassAndMonotonicThroughWindowRetries() {
    let audit = ModelEvents()
    let progress = InferenceProgress { audit.add("\($0.stage) \($0.percent)") }
    progress.report(.transcribing)
    progress.transcribed(100, range: 0..<300, sampleCount: 1_000)
    progress.transcribed(60, range: 0..<300, sampleCount: 1_000)
    progress.transcribed(50, range: 300..<800, sampleCount: 1_000)
    progress.transcribed(100, range: 800..<1_001, sampleCount: 1_000)
    progress.transcribed(100, range: 800..<1_000, sampleCount: 1_000)
    progress.separated(0, of: 0)
    progress.separated(1, of: 2)
    progress.separated(2, of: 1)
    progress.separated(.max, of: .max)
    progress.report(.refining)
    progress.report(.transcribing, percent: 100)
    progress.report(.matching)
    #expect(audit.log == ["transcribing 0", "transcribing 30", "transcribing 55",
                          "transcribing 100", "separating 50", "separating 100", "refining 0", "matching 0"])
    let log = ModelEvents()
    let throttled = InferenceProgress { log.add(String($0.percent)) }
    for i: Int32 in 0...10_000 { throttled.separated(i, of: 10_000) }
    #expect(log.log.count == 21)
}

private struct ReadingDecoder: FinalRecognizer {
    let partial: Bool
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        let words = [
            RecognizedToken(text: "Meet", startMS: 20, endMS: 200, timing: .word),
            RecognizedToken(text: "there.", startMS: 205, endMS: 340, timing: .word),
            RecognizedToken(text: "हाँ।", startMS: 1600, endMS: 1775, timing: .word)
        ]
        if partial { throw PartialRecognitionFailure(tokens: words, missingMS: [1800..<1900]) }
        return words
    }
}

@Test(arguments: [false, true])
func readerUsesOnlyFinalWordsBeforeSeparation(partial: Bool) async throws {
    let audit = ModelEvents()
    let session = SessionInference(preview: nil, final: { ReadingDecoder(partial: partial) },
                                   speaker: { MockDecoder("speaker", audit) },
                                   reading: { id, text in audit.add(id.rawValue + " " + text.joined(separator: "|")) })
    let request = SessionStart(meetingID: .init(rawValue: "reading"), localStart: Date(),
                               timeZoneID: "UTC", configurationID: "reading")
    _ = await ImportedSpeech.transcribe(request, samples: [Float](repeating: 0.1, count: 32000),
                                       final: session, diarizer: session)
    let reads = audit.log.filter { $0.hasPrefix("reading ") }
    #expect(reads == (partial ? [] : ["reading Meet there.|हाँ।"]))
    if !partial { #expect(audit.log.first == reads.first) }
    #expect(audit.log.contains("diarize"))
}

@Test func readerKeepsEveryWordInBoundedPassagesAndHonorsCancellation() async {
    let audit = ModelEvents()
    let session = SessionInference(preview: nil, final: { ReadingDecoder(partial: false) },
                                  speaker: { MockDecoder("speaker", audit) },
                                  reading: { _, text in text.forEach(audit.add) })
    let words = (0..<300).map { Word(id:"w-\($0)", text:"text\($0)") }
    let id = MeetingID(rawValue:"order")
    session.offerReading(id, words: [])
    await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        session.offerReading(id, words: words)
    }.value
    #expect(audit.log.isEmpty)
    session.offerReading(id, words: words)
    #expect(audit.log.count == 7)
    #expect(audit.log.joined(separator: " ") == words.map(\.text).joined(separator: " "))
}
