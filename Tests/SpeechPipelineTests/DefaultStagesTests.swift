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
    #expect(result.speakerIDs.count == (ambiguous ? 2 : 3))
    #expect(result.words.map(\.text) == source.tokens(correction: "नहीं").map(\.text))
    #expect(result.turns.flatMap(\.wordIDs) == result.words.map(\.id))
    let disputed = result.turns.filter { $0.wordReviewReasons.contains(.draftFinalDisagreement) }
    let correction = try #require(disputed.first)
    #expect(disputed.count == 1)
    #expect(correction.status == .resolved)
    if ambiguous {
        // Both 50/50 ties take the first covering segment. The two-word
        // C island between A turns then folds into the first turn.
        #expect(result.turns.map(\.text) == ["Proceed? नहीं Later. Wait. Fine.", "Okay."])
        #expect(correction.wordIDs == result.words.prefix(5).map(\.id))
        #expect(correction.speakerID == result.speakerIDs.first)
        #expect(correction.overlap)
    } else {
        #expect(result.turns.map(\.text) == ["Proceed?", "नहीं", "Later. Wait.", "Fine.", "Okay."])
        #expect(correction.wordIDs == [result.words[1].id])
        #expect(correction.speakerID == result.turns.last?.speakerID)
        #expect(correction.speakerID != result.turns.first?.speakerID)
    }
    let overlap = try #require(result.turns.first { $0.wordIDs.contains(result.words[3].id) })
    #expect(overlap.overlap && overlap.status == .resolved)
    #expect(overlap.speakerID != nil)
    #expect(overlap.speakerReviewReasons == [.overlap])
    #expect(result.stageTimings.filter { $0.stage == "capture" }.count == 1)
}

private final class TraceClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = 900
    func tick(_ ms: Int) { lock.withLock { time += ms } }
    func now() -> Int { lock.withLock { time } }
}

@Test func traceUsesOneClockAndExportsOnlyMeasurements() async throws {
    let source = Exchange(ambiguous: false)
    let clock = TraceClock()
    let trace = RunTrace(build: 8, revision: "f4837cf", nowMS: { clock.now() })
    let digest = String(repeating: "a", count: 64)
    trace.beginModel(.liveRecognition, url: URL(fileURLWithPath: "/private/Secret/live.bin"), sha256: digest)
    clock.tick(20)
    trace.endModel(.liveRecognition, loaded: true)
    let session = LocalSpeechSession.make(capture: source, assets: source, live: source, final: source,
                                          diarizer: source, trace: trace, windowMS: 600, stepMS: 300)
    let id = MeetingID()
    try await session.start(SessionStart(meetingID: id, localStart: Date(timeIntervalSince1970: 0),
                                         timeZoneID: "UTC", configurationID: "Secret"))
    var iterator = session.events.makeAsyncIterator()
    for i in 0..<2 {
        clock.tick(300)
        let samples = Array(repeating: Float.zero, count: 160) + Array(repeating: Float(0.25), count: 4640)
        source.input.yield(.samples(startSample: i * 4800, samples: samples))
        guard case .snapshot = await iterator.next() else { Issue.record("Missing emission"); return }
        #expect(trace.snapshot().marks["firstVisibleDraft"] == (i == 0 ? nil : 322))
        clock.tick(2)
        trace.mark(.firstVisibleDraft)
    }
    trace.mark(.stopTap)
    clock.tick(5)
    trace.mark(.stopTap)
    await session.requestStop()
    while await iterator.next() != nil {}
    clock.tick(31)
    trace.mark(.labelledTranscript)
    let report = trace.snapshot()
    #expect(report.models["liveRecognition"]?.endMS == 20)
    #expect(report.models["liveRecognition"]?.sha256 == digest)
    #expect(report.marks["micStart"] == 20)
    #expect(report.marks["firstAudible"] == 30)
    #expect(report.marks["firstVisibleDraft"] == 322)
    #expect(report.snapshots.map(\.emittedMS) == [320, 622])
    #expect(report.marks["stopTap"] == 624)
    #expect(report.marks["drainEnd"] == 629)
    #expect(report.stages.map(\.stage) == ["finalASR", "diarization", "attribution"])
    #expect(report.stages.allSatisfy { $0.startMS == 629 && $0.endMS == 629 })
    #expect(report.marks["delivery"] == 629)
    #expect(report.marks["labelledTranscript"] == 660)
    #expect(report.disputes?["negation"] == 1)
    #expect(report.counts?.overlap == 1)
    #expect(report.counts?.words == 6)
    #expect(report.counts?.speakers == 3)
    #expect(report.stepMS == 300)
    #expect(report.maxIslandWords == 2 && report.maxIslandMS == 1000)
    #expect(report.minCoverage == nil && report.minLead == nil)
    #expect(report.voiceCheckMinimumMS == nil && report.competingVoiceCutoffMS == nil)
    #if DEBUG || DEVICE_KIT
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent(".build/\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: file) }
    try trace.export(to: file)
    let data = try Data(contentsOf: file)
    let json = String(decoding: data, as: UTF8.self)
    for forbidden in ["Secret", "Proceed", "नहीं", "हाँ", "samples", "speakerID"] {
        #expect(!json.contains(forbidden))
    }
    let decoded = try JSONDecoder().decode(RunTrace.Report.self, from: data)
    #expect(decoded.models["liveRecognition"]?.file == "live.bin")
    #expect(throws: CocoaError.self) { try trace.export(to: URL(string: "https://invalid.example/trace")!) }
    #endif
}
