import Foundation
import MeetingContract
import SpeechPipeline
import Testing

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var ms = 700
    func tick(_ amount: Int) { lock.withLock { ms += amount } }
    func now() -> Int { lock.withLock { ms } }
}

private actor Gate {
    let (entered, signal) = AsyncStream<Void>.makeStream()
    private(set) var returned = false
    private(set) var wasCancelled = false
    private var continuation: CheckedContinuation<Void, Never>?
    func wait() async {
        await withCheckedContinuation {
            continuation = $0
            signal.yield(())
        }
        wasCancelled = Task.isCancelled
        returned = true
    }
    func untilWaiting() async {
        var iterator = entered.makeAsyncIterator()
        await iterator.next()
    }
    func release() {
        continuation?.resume()
        continuation = nil
    }
}

private let frame = Array(repeating: Float(0.25), count: 16)
private let first = CaptureEvent.samples(startSample: 0, samples: frame)
private let tail = CaptureEvent.samples(startSample: 16, samples: [0.75])

private actor Fake: AudioCaptureSource, ModelAssetCatalog, LiveRecognizer, FinalRecognizer,
                    CaptionStage, SpeakerDiarizer, TranscriptStage {
    enum Fault { case none, live, asr, prefix, diarization, assembly, silence }
    let fault: Fault
    let liveGate: Gate?
    let finalGate: Gate?
    let burstComplete: Gate?
    var burstIndex = 0
    let end: [CaptureEvent]
    nonisolated let clock = Clock()
    let (stream, input) = AsyncStream<CaptureEvent>.makeStream()
    var starts = 0
    var stops = 0
    var previews: [[Float]] = []
    var offsets: [Int] = []
    var finals: [[Float]] = []
    var speakers: [[Float]] = []
    var modes: [SpeakerCountMode] = []
    var assemblies = 0

    init(_ fault: Fault = .none, live: Gate? = nil, final: Gate? = nil, burst: Gate? = nil, end: [CaptureEvent] = []) {
        self.fault = fault
        liveGate = live
        finalGate = final
        burstComplete = burst
        self.end = end
    }

    nonisolated func session(assets: (any ModelAssetCatalog)? = nil) -> LocalSpeechSession {
        LocalSpeechSession(capture: self, assets: assets ?? self, live: self, final: self,
                           diarizer: self, captions: self, transcript: self,
                           windowMS: 2, stepMS: 1, nowMS: { self.clock.now() })
    }
    nonisolated func url(for asset: SpeechAsset) -> URL? { nil }
    func readiness() -> SpeechReadiness { .ready }
    func start() -> AsyncStream<CaptureEvent> {
        starts += 1
        if let burstComplete {
            return AsyncStream(unfolding: { await self.burst(burstComplete) })
        }
        return stream
    }

    // The next pull begins only after the previous frame was consumed.
    private func burst(_ gate: Gate) async -> CaptureEvent? {
        if burstIndex == 5 {
            await gate.wait()
            return nil
        }
        defer { burstIndex += 1 }
        return .samples(startSample: burstIndex * frame.count, samples: frame)
    }
    func send(_ event: CaptureEvent) { input.yield(event) }
    func finishEarly() { input.finish() }
    func stop() async {
        await burstComplete?.release()
        stops += 1
        await Task.yield()
        end.forEach { input.yield($0) }
        clock.tick(2)
        input.finish()
    }
    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        previews.append(samples)
        offsets.append(windowStartMS)
        if previews.count == 1 { await liveGate?.wait() }
        if fault == .live { throw SpeechFailure.recognitionFailed }
        return [.init(text: "draft", timing: .unknown)]
    }
    func snapshot(meetingID: MeetingID, sequence: Int, window: Range<Int>,
                  micLevel: Double, tokens: [RecognizedToken]) -> LiveSnapshot? {
        LiveSnapshot(meetingID: meetingID, sequence: sequence, elapsedMS: window.upperBound,
                     micLevel: micLevel, stableText: "", draftText: tokens[0].text)
    }
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        finals.append(samples)
        await finalGate?.wait()
        clock.tick(7)
        #expect(startMS == 0)
        let tokens = [RecognizedToken(text: samples.last == 0.75 ? "सोमवार" : "later", startMS: 0,
                                      endMS: 1, timing: .segment)]
        if fault == .asr { throw SpeechFailure.recognitionFailed }
        if fault == .prefix { throw PartialRecognitionFailure(tokens: tokens) }
        return fault == .silence ? [] : tokens
    }
    func diarize(samples: [Float], mode: SpeakerCountMode) throws -> [DiarizationSegment] {
        speakers.append(samples)
        modes.append(mode)
        clock.tick(5)
        if fault == .diarization { throw SpeechFailure.attributionFailed }
        return [DiarizationSegment(localSpeaker: "local", startMS: 0, endMS: 1)]
    }
    func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                  segments: [DiarizationSegment]) throws -> TranscriptParts {
        assemblies += 1
        clock.tick(3)
        if fault == .assembly { throw SpeechFailure.attributionFailed }
        #expect(segments.first?.localSpeaker == "local")
        let speaker = SpeakerID(rawValue: meetingID.rawValue + "-1")
        let token = tokens[0]
        let word = Word(id: "1", text: token.text, startMS: token.startMS,
                        endMS: token.endMS, timingQuality: token.timing)
        let turn = Turn(id: "a", wordIDs: [word.id], text: word.text, speakerID: speaker, status: .resolved)
        return TranscriptParts(words: [word], turns: [turn], speakerIDs: [speaker])
    }
}

private func request() -> SessionStart {
    SessionStart(meetingID: MeetingID(), localStart: Date(timeIntervalSince1970: 0),
                 timeZoneID: "UTC", configurationID: "test")
}

private func events(_ session: LocalSpeechSession) async -> [SpeechEvent] {
    var result: [SpeechEvent] = []
    for await event in session.events { result.append(event) }
    return result
}

@Suite(.timeLimit(.minutes(1)))
struct PipelineTests {
    @Test func stopRaceDrainsTailOnceAndUsesOneClock() async throws {
        let fake = Fake(end: [tail])
        let session = fake.session()
        let start = request()
        try await session.start(start)
        await #expect(throws: SpeechFailure.duplicateStart) { try await session.start(request()) }
        await session.cleanup(MeetingID())
        await fake.send(first)
        fake.clock.tick(10)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<12 { group.addTask { await session.requestStop() } }
        }
        let output = await events(session)
        #expect(output.filter { if case .terminal = $0 { true } else { false } }.count == 1)
        guard case .terminal(start.meetingID, .complete(let t)) = output.last else {
            Issue.record("Expected complete result")
            return
        }
        #expect(await fake.starts == 1)
        #expect(await fake.stops == 1)
        #expect(await fake.finals == [frame + [0.75]])
        #expect(await fake.speakers == [frame + [0.75]])
        #expect(await fake.modes == [.automatic])
        #expect(t.words.map(\.text) == ["सोमवार"])
        #expect(t.durationMS == 10)
        #expect(t.stageTimings.map(\.stage) == ["capture", "captureEnd", "finalASR", "diarization",
                                               "attribution", "delivery"])
        #expect(t.stageTimings.map(\.startMS) == [0, 10, 12, 19, 24, 27])
        #expect(t.stageTimings.map(\.endMS) == [10, 12, 19, 24, 27, 27])
        await session.cleanup(start.meetingID)
        #expect(await fake.stops == 1)
    }

    @Test func latePreviewCannotDelayOrReplaceFinal() async throws {
        let live = Gate()
        let final = Gate()
        let fake = Fake(live: live, final: final)
        let session = fake.session()
        try await session.start(request())
        await fake.send(first)
        await live.untilWaiting()
        await session.requestStop()
        await final.untilWaiting()
        await live.release()
        await final.release()
        let output = await events(session)
        #expect(output.count == 2)
        guard case .progress = output.first, case .terminal(_, .complete) = output.last else {
            Issue.record("Late snapshot or missing final")
            return
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func hiddenRecordingRetainsTheWholeSignalWithoutLiveRecognition() async throws {
        let fake = Fake()
        let session = fake.session()
        try await session.start(request())
        await session.setPreviewVisible(false, revision: 3)
        await session.setPreviewVisible(true, revision: 2) // late foreground notification
        for index in 0..<120 {
            await fake.send(.samples(startSample: index * frame.count, samples: frame))
        }
        await session.requestStop()
        let result = await events(session)
        #expect(await fake.previews.isEmpty)
        #expect(await fake.stops == 1)
        #expect(await fake.finals == [Array(repeating: Float(0.25), count: 120 * frame.count)])
        let original = await fake.finals
        #expect(await fake.speakers == original)
        #expect(result.contains { if case .terminal(_, .complete) = $0 { true } else { false } })
    }

    @Test(.timeLimit(.minutes(1)))
    func latestVisibilityWinsEvenWhenThePreviousCaptionIgnoresCancellation() async throws {
        let gate = Gate()
        let fake = Fake(live: gate)
        let session = fake.session()
        try await session.start(request())
        await fake.send(first)
        await gate.untilWaiting()
        await session.setPreviewVisible(false, revision: 1)
        await session.setPreviewVisible(true, revision: 3)
        await session.setPreviewVisible(false, revision: 2)
        let resumed = Array(repeating: Float(0.4), count: 16)
        await fake.send(.samples(startSample: frame.count, samples: resumed))
        await gate.release()
        var iterator = session.events.makeAsyncIterator()
        guard case .snapshot(let update) = await iterator.next() else {
            Issue.record("Expected only the new caption")
            return
        }
        #expect(update.elapsedMS == 2 && update.sequence == 2)
        #expect(await gate.wasCancelled)
        #expect(await fake.previews == [frame, resumed])
        #expect(await fake.offsets == [0, 1])
        await session.requestStop()
        while await iterator.next() != nil {}
        #expect(await fake.finals == [frame + resumed])
    }

    @Test func busyDecoderSkipsInterveningStepsWithoutLosingAudio() async throws {
        let live = Gate()
        let consumed = Gate()
        let fake = Fake(live: live, burst: consumed)
        let session = fake.session()
        try await session.start(request())
        await live.untilWaiting()
        await consumed.untilWaiting()
        await live.release()
        var iterator = session.events.makeAsyncIterator()
        for expected in [1, 5] {
            guard case .snapshot(let snapshot) = await iterator.next() else {
                Issue.record("Expected replacement window")
                return
            }
            #expect(snapshot.elapsedMS == expected)
        }
        await session.requestStop()
        while await iterator.next() != nil {}
        #expect(await fake.offsets == [0, 3])
        #expect(await fake.finals.first?.count == 80)
    }

    @Test func rollingWindowAndIncreasingSnapshots() async throws {
        let fake = Fake()
        let session = fake.session()
        let start = request()
        try await session.start(start)
        var iterator = session.events.makeAsyncIterator()
        for index in 0..<4 {
            let samples = Array(repeating: Float(index), count: 16)
            await fake.send(.samples(startSample: index * 16, samples: samples))
            guard case .snapshot(let snapshot) = await iterator.next() else {
                Issue.record("Expected live update")
                return
            }
            #expect(snapshot.meetingID == start.meetingID)
            #expect(snapshot.sequence == index + 1)
            #expect(snapshot.elapsedMS == index + 1)
        }
        await session.requestStop()
        while await iterator.next() != nil {}
        #expect(await fake.offsets == [0, 0, 1, 2])
        #expect(await fake.previews.last == Array(repeating: Float(2), count: 16) + Array(repeating: Float(3), count: 16))
        #expect(await fake.finals.first?.count == 64)
    }

    @Test(arguments: [Fake.Fault.diarization, .assembly])
    fileprivate func speakerFailureKeepsOriginalWords(_ fault: Fake.Fault) async throws {
        let fake = Fake(fault, end: [first, tail])
        let session = fake.session()
        try await session.start(request())
        await session.requestStop()
        guard case .terminal(_, .partial(let t, let gaps)) = await events(session).last else {
            Issue.record("Missing partial")
            return
        }
        #expect(t.words.map(\.text) == ["सोमवार"])
        #expect(t.words.first?.timingQuality == .segment)
        #expect(t.speakerIDs.isEmpty)
        #expect(t.turns.first?.speakerID == nil)
        #expect(t.turns.first?.status == .unresolved)
        #expect(t.turns.first?.speakerReviewReasons == [.insufficientEvidence])
        #expect(t.turns.first?.wordReviewReasons == [])
        #expect(gaps == [Gap(reason: .attributionFailed)])
    }

    @Test func previewFailureIsVisibleAndFinalStillRuns() async throws {
        let fake = Fake(.live)
        let session = fake.session()
        let start = request()
        try await session.start(start)
        var iterator = session.events.makeAsyncIterator()
        await fake.send(first)
        #expect(await iterator.next() == .progress(meetingID: start.meetingID, stage: "liveRecognitionFailed"))
        guard case .snapshot(let mic) = await iterator.next() else { Issue.record("Missing meter"); return }
        #expect(mic.sequence == 1 && mic.elapsedMS == 1)
        await fake.send(.samples(startSample: 16, samples: frame))
        guard case .snapshot(let next) = await iterator.next() else { Issue.record("Missing next meter"); return }
        #expect(next.sequence == 2 && next.elapsedMS == 2)
        await session.requestStop()
        _ = await iterator.next()
        guard case .terminal(_, .complete(let t)) = await iterator.next() else {
            Issue.record("Preview failure discarded final audio")
            return
        }
        #expect(t.words.map(\.text) == ["later"])
    }

    @Test func failedRecognitionWithoutText() async throws {
        let fake = Fake(.asr, end: [first])
        let session = fake.session()
        let start = request()
        try await session.start(start)
        await session.requestStop()
        #expect(await events(session).last == .terminal(meetingID: start.meetingID,
                                                       outcome: .failed(.recognitionFailed, partial: nil)))
        #expect(await fake.speakers.isEmpty)
    }

    @Test(arguments: [Fake.Fault.prefix, .asr])
    fileprivate func recognitionFailureKeepsOnlyFinalPrefixAndReviewsSnapshot(_ fault: Fake.Fault) async throws {
        let fake = Fake(fault)
        let session = fake.session()
        try await session.start(request())
        var iterator = session.events.makeAsyncIterator()
        await fake.send(first)
        _ = await iterator.next()
        await session.requestStop()
        _ = await iterator.next()
        let terminal = await iterator.next()
        if fault == .asr {
            guard case .terminal(_, .failed(.recognitionFailed, let t?)) = terminal else {
                Issue.record("Unconfirmed preview must not become final speech")
                return
            }
            #expect(t.words.isEmpty && t.turns.isEmpty)
            #expect(t.reviewItems.contains { $0.category == .unconfirmedSpeech && $0.draftReading == "draft" })
            #expect(t.gaps == [Gap(reason: .recognitionFailed)])
            return
        }
        guard case .terminal(_, .partial(let t, let gaps)) = terminal else {
            Issue.record("Missing recovery")
            return
        }
        #expect(t.words.map(\.text) == ["later"])
        #expect(t.turns.first?.wordReviewReasons.contains(.unclearWords) == true)
        #expect(t.turns.first?.speakerID == nil)
        #expect(gaps == [Gap(reason: .recognitionFailed)])
    }

    @Test func cancellationReleasesCaptureBeforeAcknowledgement() async throws {
        let fake = Fake(end: [tail])
        let session = fake.session()
        let start = request()
        try await session.start(start)
        var iterator = session.events.makeAsyncIterator()
        async let cancellation: Void = session.cancel()
        let terminal = await iterator.next()
        let atDelivery = fake.clock.now()
        await cancellation
        #expect(terminal == .terminal(meetingID: start.meetingID, outcome: .cancelled))
        #expect(atDelivery == 702)
        #expect(await iterator.next() == nil)
        await session.cleanup(start.meetingID)
        #expect(await fake.stops == 1)
        #expect(await fake.finals.isEmpty)
    }

    @Test func cleanupInvalidatesUncooperativeFinalizer() async throws {
        let gate = Gate()
        let fake = Fake(final: gate, end: [first])
        let session = fake.session()
        let start = request()
        try await session.start(start)
        await session.requestStop()
        await gate.untilWaiting()
        let cleaning = Task { await session.cleanup(start.meetingID) }
        let output = await events(session)
        await gate.release()
        await cleaning.value
        await session.cleanup(start.meetingID)
        #expect(output == [.progress(meetingID: start.meetingID, stage: "finalising"),
                           .terminal(meetingID: start.meetingID, outcome: .cancelled)])
        #expect(await fake.stops == 1)
        #expect(await fake.assemblies == 0)
    }

    @Test func backToBackSessionsAreIndependent() async throws {
        let one = Fake(end: [first, tail])
        let two = Fake(end: [.samples(startSample: 0, samples: [-0.5])])
        var originals: [OriginalTranscript] = []
        for fake in [one, two] {
            let session = fake.session()
            let start = request()
            try await session.start(start)
            await session.requestStop()
            guard case .terminal(start.meetingID, .complete(let t)) = await events(session).last else {
                Issue.record("Missing result")
                return
            }
            originals.append(t)
            await session.cleanup(start.meetingID)
        }
        #expect(originals[0].speakerIDs != originals[1].speakerIDs)
        #expect(originals.flatMap(\.words).map(\.text) == ["सोमवार", "later"])
        #expect(await two.finals == [[-0.5]])
    }

    @Test func gapPreservesTimelineAndEarlyExitFinalizes() async throws {
        let fake = Fake()
        let session = fake.session()
        try await session.start(request())
        let gap = Gap(startMS: 1, endMS: 2, reason: .interruption)
        let loss = Gap(startMS: 3, reason: .inputLost)
        await fake.send(first)
        await fake.send(.gap(gap))
        await fake.send(.samples(startSample: 32, samples: frame))
        await fake.send(.gap(loss))
        await fake.finishEarly()
        guard case .terminal(_, .partial(let t, let gaps)) = await events(session).last else {
            Issue.record("Input loss hidden")
            return
        }
        #expect(t.gaps == gaps)
        #expect(gaps == [gap, loss])
        #expect(await fake.finals == [frame + Array(repeating: 0, count: 16) + frame])
        #expect(await fake.stops == 1)
    }

    @Test func emptyCaptureAndSilence() async throws {
        for fake in [Fake(), Fake(.silence, end: [first])] {
            let session = fake.session()
            try await session.start(request())
            await session.requestStop()
            guard case .terminal(_, .complete(let t)) = await events(session).last else {
                Issue.record("Missing empty result")
                return
            }
            #expect(t.status == .empty)
            #expect(t.speakerIDs.isEmpty && t.turns.isEmpty && t.words.isEmpty)
            #expect(await fake.speakers.isEmpty)
        }
    }

    @Test func localCatalogChecksAllFourFiles() async {
        let local = URL(fileURLWithPath: #filePath)
        var files: [SpeechAsset: URL] = [.liveRecognition: local, .finalRecognition: local,
                                        .segmentation: local, .embedding: local]
        #expect(await LocalModelAssets(files: files).readiness() == .ready)
        files[.embedding] = local.deletingLastPathComponent()
        #expect(await LocalModelAssets(files: files).readiness() == .unavailable(.invalidAsset(.embedding)))
    }

    @Test func missingOrRemoteAssetBlocksCapture() async {
        let fake = Fake()
        let assets = LocalModelAssets(files: [:])
        let session = fake.session(assets: assets)
        #expect(await session.readiness() == .unavailable(.missingAsset(.liveRecognition)))
        await #expect(throws: SpeechFailure.missingAsset(.liveRecognition)) { try await session.start(request()) }
        #expect(await fake.starts == 0)
        let remote = LocalModelAssets(files: [.liveRecognition: URL(string: "https://invalid.example/model")!])
        #expect(await remote.readiness() == .unavailable(.invalidAsset(.liveRecognition)))
        #expect(remote.url(for: .liveRecognition) == nil)
    }
}

@Test("H2-C1-7", arguments: [true, false])
func H2_C1_7_cleanupJoinsReaders(live: Bool) async throws {
    let gate = Gate()
    let fake = live ? Fake(live: gate) : Fake(final: gate, end: [first])
    let session = fake.session()
    let start = request()
    try await session.start(start)
    if live { await fake.send(first) } else { await session.requestStop() }
    await gate.untilWaiting()
    let delayedReturn = Task {
        // The terminal closes the stream even while the decoder ignores cancellation.
        let output = await events(session)
        try await Task.sleep(for: .milliseconds(40))
        await gate.release()
        return output
    }
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<2 {
            group.addTask {
                await session.cleanup(start.meetingID)
                #expect(await gate.returned)
            }
        }
    }
    let output = try await delayedReturn.value
    await session.cleanup(start.meetingID)
    #expect(await gate.wasCancelled)
    #expect(output.last == .terminal(meetingID: start.meetingID, outcome: .cancelled))
    #expect(await fake.stops == 1)
}

@Test func H2_C1_7_cleanupAfterTerminalJoinsLiveReader() async throws {
    let gate = Gate()
    let fake = Fake(live: gate)
    let session = fake.session()
    let start = request()
    try await session.start(start)
    await fake.send(first)
    await gate.untilWaiting()
    await session.requestStop()
    guard case .terminal(_, .complete) = await events(session).last else {
        await gate.release()
        Issue.record("Stop lost its terminal")
        return
    }
    let release = Task {
        try await Task.sleep(for: .milliseconds(40))
        await gate.release()
    }
    await session.cleanup(start.meetingID)
    #expect(await gate.returned)
    #expect(await gate.wasCancelled)
    try await release.value
}
