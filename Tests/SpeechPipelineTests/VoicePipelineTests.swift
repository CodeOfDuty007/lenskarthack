import Foundation
import MeetingContract
import SpeechPipeline
import Testing

/// Verifies that optional voice matching sees the final, validated IDs and
/// original samples without changing the immutable transcript.
private actor VoiceProbe: VoiceAnalyzingDiarizer, AudioCaptureSource, ModelAssetCatalog,
                         LiveRecognizer, FinalRecognizer {
    nonisolated let input: AsyncStream<CaptureEvent>.Continuation
    private let stream: AsyncStream<CaptureEvent>
    private(set) var observations: [String] = []
    init() { (stream, input) = AsyncStream.makeStream() }
    nonisolated func url(for asset: SpeechAsset) -> URL? { nil }
    func readiness() async -> SpeechReadiness { .ready }
    func start() async throws -> AsyncStream<CaptureEvent> { stream }
    func stop() async { input.finish() }
    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] { [] }
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        [RecognizedToken(text: "Hello.", startMS: 0, endMS: 900, timing: .word)]
    }
    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        [.init(localSpeaker: "9", startMS: 0, endMS: 1_000)]
    }
    func analyzeVoices(meetingID: MeetingID, samples: [Float], turns: [Turn],
                       segments: [DiarizationSegment]) async {
        #expect(samples.count == 16_000)
        #expect(samples.allSatisfy { $0 == 0.125 })
        #expect(segments.first?.localSpeaker == "9")
        #expect(turns.first?.speakerID?.rawValue == "voice-1")
        observations.append(meetingID.rawValue)
    }
}

@Test(arguments: [false, true]) func optionalPostAttributionMatching(gap: Bool) async throws {
    let source = VoiceProbe()
    let session = LocalSpeechSession.make(capture: source, assets: source, live: source, final: source,
                                          diarizer: source, windowMS: 8_000, stepMS: 1_000)
    let id = MeetingID()
    try await session.start(SessionStart(meetingID: id, localStart: Date(), timeZoneID: "UTC",
                                         configurationID: "voice-mapping"))
    let start = gap ? 160 : 0
    source.input.yield(.samples(startSample: start, samples: .init(repeating: 0.125, count: 16_000-start)))
    await session.requestStop()
    var output: OriginalTranscript?
    for await event in session.events {
        switch event {
        case .terminal(_, .complete(let transcript)), .terminal(_, .partial(let transcript, _)):
            output = transcript
        default: break
        }
    }
    let transcript = try #require(output)
    #expect(transcript.turns.first?.speakerID?.rawValue == "voice-1")
    #expect(transcript.words.map(\.text) == ["Hello."])
    let observed = await source.observations
    #expect(observed == (gap ? [] : [id.rawValue]))
    #expect(transcript.stageTimings.contains { $0.stage == "voiceMatching" } == !gap)
}

@Test func importUsesVoiceMatching() async {
    let source = VoiceProbe(), id = MeetingID()
    let request = SessionStart(meetingID: id, localStart: Date(), timeZoneID: "UTC", configurationID: "import")
    let outcome = await ImportedSpeech.transcribe(request, samples: .init(repeating: 0.125, count: 16_000),
                                                  final: source, diarizer: source)
    guard case .complete(let transcript) = outcome else { Issue.record("Expected completed file"); return }
    let observations = await source.observations
    #expect(observations == [id.rawValue])
    #expect(transcript.turns.first?.speakerID?.rawValue == "voice-1")
}
