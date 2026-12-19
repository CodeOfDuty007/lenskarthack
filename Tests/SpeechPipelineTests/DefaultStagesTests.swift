import Foundation
import MeetingContract
import SpeechPipeline
import Testing

private struct Exchange: AudioCaptureSource, ModelAssetCatalog, LiveRecognizer, FinalRecognizer, SpeakerDiarizer {
    let stream: AsyncStream<CaptureEvent>
    let input: AsyncStream<CaptureEvent>.Continuation
    let ambiguous: Bool

    init(ambiguous: Bool) {
        self.ambiguous = ambiguous
        (stream, input) = AsyncStream.makeStream()
    }

    func readiness() async -> SpeechReadiness { .ready }
    func url(for asset: SpeechAsset) -> URL? { nil }
    func start() async throws -> AsyncStream<CaptureEvent> { stream }
    func stop() async { input.finish() }

    func tokens(correction: String) -> [RecognizedToken] {
        [("Proceed?", 0, 100), (correction, 100, 170), ("Later.", 200, 300),
         ("Wait.", 300, 400), ("Fine.", 400, 500), ("Okay.", 500, 600)].map {
            RecognizedToken(text: $0.0, startMS: $0.1, endMS: $0.2, timing: .word)
        }
    }

    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        let end = windowStartMS + samples.count / 16
        return tokens(correction: "हाँ").filter { $0.startMS! >= windowStartMS && $0.endMS! <= end }
    }

    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        #expect(samples.count == 600 * 16)
        return tokens(correction: "नहीं")
    }

    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        #expect(mode == .automatic)
        let split = ambiguous ? 135 : 100
        return [.init(localSpeaker: "a", startMS: 0, endMS: split),
                .init(localSpeaker: "b", startMS: split, endMS: 170),
                .init(localSpeaker: "c", startMS: 200, endMS: 400),
                .init(localSpeaker: "a", startMS: 300, endMS: 500),
                .init(localSpeaker: "b", startMS: 500, endMS: 600)]
    }
}

@Test(arguments: [false, true])
func defaultExchange(ambiguous: Bool) async throws {
    let source = Exchange(ambiguous: ambiguous)
    let session = LocalSpeechSession.make(capture: source, assets: source, live: source,
                                          final: source, diarizer: source, windowMS: 400, stepMS: 200)
    let id = MeetingID()
    try await session.start(SessionStart(meetingID: id, localStart: Date(timeIntervalSince1970: 0),
                                         timeZoneID: "UTC", configurationID: "fixture"))
    var iterator = session.events.makeAsyncIterator()
    for index in 0..<3 {
        let samples = (0..<3200).map { Float(index == 0 && $0 >= 1600 ? 0.01 : 0.5) }
        source.input.yield(.samples(startSample: index * 3200, samples: samples))
        guard case .snapshot(let snapshot) = await iterator.next() else {
            Issue.record("Missing live window")
            return
        }
        #expect(snapshot.sequence == index + 1)
        if index == 2 { #expect(snapshot.stableText == "Proceed? हाँ") }
    }
    await session.requestStop()
    await session.requestStop()
    var outcomes: [TerminalOutcome] = []
    while let event = await iterator.next() {
        switch event {
        case .terminal(id, let result): outcomes.append(result)
        case .progress: break
        default: Issue.record("Late preview or wrong meeting")
        }
    }
    #expect(outcomes.count == 1)
    guard case .complete(let result) = outcomes.first else {
        Issue.record("Expected labelled transcript")
        return
    }
    #expect(result.speakerIDs.count == 3)
    #expect(result.words.map(\.text) == source.tokens(correction: "नहीं").map(\.text))
    #expect(result.turns.flatMap(\.wordIDs) == result.words.map(\.id))
    let disputed = result.turns.filter { $0.wordReviewReasons.contains(.draftFinalDisagreement) }
    let correction = try #require(disputed.first)
    #expect(disputed.count == 1)
    #expect(correction.wordIDs == [result.words[1].id])
    #expect(correction.text == "नहीं")
    let returning = try #require(result.turns.last?.speakerID)
    if ambiguous {
        #expect(correction.status == .unresolved && correction.speakerID == nil)
        #expect(!correction.speakerReviewReasons.isEmpty)
    } else {
        #expect(correction.status == .resolved && correction.speakerID == returning)
        #expect(correction.speakerID != result.turns.first?.speakerID)
    }
    let overlap = try #require(result.turns.first { $0.wordIDs.contains(result.words[3].id) })
    #expect(overlap.overlap && overlap.status == .overlap)
    #expect(overlap.speakerID == nil)
    #expect(overlap.speakerReviewReasons.contains(.overlap))
    #expect(result.stageTimings.filter { $0.stage == "capture" }.count == 1)
}
