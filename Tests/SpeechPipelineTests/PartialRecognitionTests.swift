import Foundation
import MeetingContract
import SpeechPipeline
import Testing

private let retained: [RecognizedToken] = [
    .init(text: "First.", startMS: 100, endMS: 800, timing: .word),
    .init(text: "दो।", startMS: 900, endMS: 1_900, timing: .word),
    .init(text: "Last.", startMS: 2_100, endMS: 2_900, timing: .word)
]
private let losses = [800..<1_000, 1_900..<2_000, 2_000..<2_100]
private let expectedGaps = losses.map { Gap(startMS: $0.lowerBound, endMS: $0.upperBound, reason: .recognitionFailed) }

private actor PartialProbe: FinalRecognizer, VoiceAnalyzingDiarizer, AudioCaptureSource,
                            LiveRecognizer, ModelAssetCatalog {
    enum Fault { case none, speaker, block, previewOnly }
    let fault: Fault
    let error: PartialRecognitionFailure
    let (entered, signal) = AsyncStream<Void>.makeStream()
    let (stream, input) = AsyncStream<CaptureEvent>.makeStream()
    private(set) var speakerFrames: [Int] = []
    private(set) var matched = false
    private(set) var interrupted = false

    init(_ spans: [Range<Int>] = losses, tokens: [RecognizedToken] = retained, fault: Fault = .none) {
        error = PartialRecognitionFailure(tokens: tokens, missingMS: spans)
        self.fault = fault
    }

    nonisolated func url(for asset: SpeechAsset) -> URL? { nil }
    func readiness() async -> SpeechReadiness { .ready }
    func start() async throws -> AsyncStream<CaptureEvent> { stream }
    func stop() async { input.finish() }
    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        fault == .previewOnly ? [retained[0]] : []
    }
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] { throw error }

    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        speakerFrames.append(samples.count)
        signal.yield(())
        if fault == .speaker { throw SpeechFailure.attributionFailed }
        if fault == .block {
            do { try await Task.sleep(for: .seconds(10)) }
            catch { interrupted = Task.isCancelled; throw error }
        }
        return [.init(localSpeaker: "A", startMS: 0, endMS: 800),
                .init(localSpeaker: "B", startMS: 800, endMS: 1_900),
                .init(localSpeaker: "C", startMS: 1_900, endMS: 3_000)]
    }

    func analyzeVoices(meetingID: MeetingID, samples: [Float], turns: [Turn],
                       segments: [DiarizationSegment]) async { matched = true }

    nonisolated func request() -> SessionStart {
        SessionStart(meetingID: MeetingID(), localStart: Date(), timeZoneID: "UTC", configurationID: "loss")
    }

    func file() async -> TerminalOutcome {
        defer { signal.finish() }
        return await ImportedSpeech.transcribe(request(), samples: .init(repeating: 0.25, count: 48_000),
                                                final: self, diarizer: self)
    }

    func live(stage: any TranscriptStage) async throws -> TerminalOutcome {
        let session = LocalSpeechSession(capture: self, assets: self, live: self, final: self, diarizer: self,
                                         captions: DefaultCaptionStage(), transcript: stage)
        try await session.start(request())
        var events = session.events.makeAsyncIterator()
        // Preserve the original timeline, including ten missing milliseconds.
        input.yield(.samples(startSample: 160, samples: .init(repeating: 0.25, count: 47_840)))
        if fault == .previewOnly {
            guard case .snapshot = await events.next() else { throw SpeechFailure.captureFailed }
        }
        await session.requestStop()
        while let event = await events.next() {
            if case .terminal(_, let outcome) = event { return outcome }
        }
        throw SpeechFailure.captureFailed
    }
}

@Test private func timedRecognitionLossKeepsUnaffectedSpeakers() async throws {
    let probe = PartialProbe()
    guard case .partial(let t, let gaps) = await probe.file() else { Issue.record("Missing partial"); return }
    #expect(gaps == expectedGaps)
    #expect(t.gaps == gaps && t.status == .partial)
    #expect(t.words.map(\.text) == retained.map(\.text))
    #expect(t.turns.map(\.status) == [.resolved, .unresolved, .resolved])
    #expect(t.turns.map(\.wordReviewReasons) == [[], [.unclearWords], []])
    #expect(t.turns.compactMap(\.speakerID).count == 2)
    #expect(t.turns.flatMap(\.wordIDs) == t.words.map(\.id))
    #expect(await probe.speakerFrames == [48_000])
    #expect(await !probe.matched)
    #expect(!t.stageTimings.contains { $0.stage == "voiceMatching" })
    let encoded = try JSONEncoder().encode(t)
    #expect(try JSONDecoder().decode(OriginalTranscript.self, from: encoded) == t)
}

@Test private func unknownOrMalformedLossKeepsPrefixUnresolved() async {
    let invalid: [[Range<Int>]] = [[], [-1..<5], [0..<0], [2_900..<3_001],
                                   [700..<900, 800..<1_000], [900..<950, 600..<650]]
    for spans in invalid {
        let probe = PartialProbe(spans)
        guard case .partial(let t, let gaps) = await probe.file() else { Issue.record("Lost words"); continue }
        #expect(t.words.map(\.text) == retained.map(\.text))
        #expect(gaps == [Gap(reason: .recognitionFailed)])
        #expect(t.turns.allSatisfy { $0.speakerID == nil && $0.wordReviewReasons.contains(.unclearWords) })
        #expect(await probe.speakerFrames.isEmpty)
        #expect(await !probe.matched)
    }
}

@Test private func missingUsableAudioDoesNotRunSpeakerModels() async {
    for tokens in [[], [.init(text: "…", timing: .unknown)]] as [[RecognizedToken]] {
        let probe = PartialProbe(tokens: tokens)
        guard case .failed(.recognitionFailed, let t?) = await probe.file() else {
            Issue.record("Empty failure lost its intervals")
            continue
        }
        #expect(t.gaps == expectedGaps && t.words.isEmpty && t.turns.isEmpty)
        #expect(await probe.speakerFrames.isEmpty)
    }
    for tokens in [retained, [.init(text: "Unplaced", timing: .unknown)]] {
        let probe = PartialProbe([0..<3_000], tokens: tokens)
        guard case .partial(let t, _) = await probe.file() else { Issue.record("Dropped words"); continue }
        #expect(t.words.count == tokens.count)
        #expect(t.turns.allSatisfy { $0.status == .unresolved && $0.wordReviewReasons.contains(.unclearWords) })
        #expect(await probe.speakerFrames.isEmpty)
    }
}

@Test private func boundedLossCannotAccountForAllUnconfirmedLiveSpeech() async throws {
    let probe = PartialProbe(tokens: [], fault: .previewOnly)
    let result = try await probe.live(stage: MissingTimeStage(fail: false))
    guard case .failed(.recognitionFailed, let t?) = result else { Issue.record("Lost preview evidence"); return }
    #expect(t.words.isEmpty && t.turns.isEmpty)
    #expect(t.gaps == [Gap(startMS: 0, endMS: 10, reason: .bufferLoss)] + expectedGaps + [Gap(reason: .recognitionFailed)])
    #expect(t.reviewItems.contains { $0.category == .unconfirmedSpeech && !$0.draftReading.isEmpty })
    #expect(await probe.speakerFrames.isEmpty)
}

@Test private func speakerFailurePreservesTimedRecognitionLoss() async {
    let probe = PartialProbe(fault: .speaker)
    guard case .partial(let t, let gaps) = await probe.file() else { Issue.record("Lost evidence"); return }
    #expect(gaps == expectedGaps + [Gap(reason: .attributionFailed)])
    #expect(t.gaps == gaps && t.speakerIDs.isEmpty)
    #expect(t.words.map(\.text) == retained.map(\.text))
    #expect(t.turns.map(\.wordReviewReasons) == [[], [.unclearWords], []])
    #expect(await !probe.matched)
}

private struct MissingTimeStage: TranscriptStage {
    let fail: Bool
    func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                  segments: [DiarizationSegment]) async throws -> TranscriptParts {
        if fail { throw SpeechFailure.attributionFailed }
        let speaker = SpeakerID(rawValue: "retained")
        let words = tokens.enumerated().map {
            Word(id: "w\($0.offset)", text: $0.element.text, startMS: $0.element.startMS,
                 endMS: $0.element.endMS, timingQuality: .word)
        }
        let turns = words.map {
            Turn(id: "t-\($0.id)", startMS: $0.startMS, endMS: $0.id == "w2" ? nil : $0.endMS,
                 wordIDs: [$0.id], text: $0.text, speakerID: speaker, status: .resolved)
        }
        return TranscriptParts(words: words, turns: turns, speakerIDs: [speaker])
    }
}

@Test(arguments: [false, true]) private func captureAndRecognitionLossRemainDistinct(assemblyFails: Bool) async throws {
    let probe = PartialProbe()
    let outcome = try await probe.live(stage: MissingTimeStage(fail: assemblyFails))
    guard case .partial(let t, let gaps) = outcome else { Issue.record("Missing partial"); return }
    let capture = Gap(startMS: 0, endMS: 10, reason: .bufferLoss)
    #expect(gaps == [capture] + expectedGaps + (assemblyFails ? [Gap(reason: .attributionFailed)] : []))
    #expect(t.gaps == gaps && t.durationMS == 3_000)
    #expect(await probe.speakerFrames == [48_000])
    #expect(await !probe.matched)
    if assemblyFails {
        #expect(t.turns.allSatisfy { $0.status == .unresolved })
    } else {
        #expect(t.turns.map(\.status) == [.resolved, .unresolved, .unresolved])
        #expect(t.turns.last?.wordReviewReasons.contains(.unclearWords) == true)
    }
}

@Test private func cancelDuringBoundedPartialDiarizationJoinsSpeakerWork() async {
    let probe = PartialProbe(fault: .block)
    let task = Task { await probe.file() }
    var entries = probe.entered.makeAsyncIterator()
    guard await entries.next() != nil else { Issue.record("Diarization never started"); return }
    task.cancel()
    #expect(await task.value == .cancelled)
    #expect(await probe.interrupted)
    #expect(await !probe.matched)
}
