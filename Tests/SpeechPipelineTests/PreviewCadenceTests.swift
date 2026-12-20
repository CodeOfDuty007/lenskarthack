import Foundation
import MeetingContract
@testable import SpeechPipeline
import Testing

private actor CadenceSource: AudioCaptureSource, ModelAssetCatalog, LiveRecognizer, FinalRecognizer, SpeakerDiarizer {
    enum Scenario { case standard, uncertain, failing }
    nonisolated let input: AsyncStream<CaptureEvent>.Continuation
    private let stream: AsyncStream<CaptureEvent>
    private let scenario: Scenario
    private(set) var previews = [Int]()
    private(set) var finalAudio = [Float]()

    init(_ scenario: Scenario = .standard) {
        (stream, input) = AsyncStream.makeStream()
        self.scenario = scenario
    }

    nonisolated func url(for asset: SpeechAsset) -> URL? { nil }
    func readiness() async -> SpeechReadiness { .ready }
    func start() async throws -> AsyncStream<CaptureEvent> { stream }
    func stop() async { input.finish() }

    private var words: [RecognizedToken] {
        [.init(text: "First.", startMS: 140, endMS: 760, timing: .word),
         .init(text: "Soft.", startMS: 10_250, endMS: 10_900, timing: .word)]
    }

    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        let end = windowStartMS + samples.count / 16
        previews.append(end)
        if scenario == .failing, previews.count <= 2 { throw SpeechFailure.recognitionFailed }
        if scenario == .uncertain, previews.count > 1 { return [] }
        return words.filter { ($0.startMS ?? 0) >= windowStartMS && ($0.endMS ?? 0) <= end }
    }

    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        finalAudio = samples
        if scenario == .uncertain { return [] }
        return words.filter { ($0.endMS ?? 0) <= samples.count / 16 }
    }

    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        [.init(localSpeaker: "A", startMS: 0, endMS: samples.count / 16)]
    }
}

struct PreviewCadenceTests {
    private let rate = 16_000

    private func start(_ source: CadenceSource) async throws -> LocalSpeechSession {
        let session = LocalSpeechSession.make(capture: source, assets: source, live: source,
                                              final: source, diarizer: source)
        try await session.start(SessionStart(meetingID: MeetingID(), localStart: Date(timeIntervalSince1970: 0),
                                             timeZoneID: "UTC", configurationID: "quiet-preview"))
        return session
    }

    private func terminal(_ session: LocalSpeechSession,
                          _ events: inout AsyncStream<SpeechEvent>.Iterator) async -> TerminalOutcome? {
        await session.requestStop()
        while let event = await events.next() {
            if case .terminal(_, let outcome) = event { return outcome }
            if case .snapshot = event { Issue.record("Late meter after Stop") }
        }
        return nil
    }

    @Test func powerTransitionsAffectPreviewsOnly() async throws {
        final class Period: @unchecked Sendable {
            private let lock = NSLock()
            private var schedule = [2_000,4_000,1_000,Int.max]
            func read() -> Int { lock.withLock { schedule.isEmpty ? 1_000 : schedule.removeFirst() } }
        }
        let period = Period(), source = CadenceSource()
        let session = LocalSpeechSession.make(capture:source,assets:source,live:source,
                                               final:source,diarizer:source,liveStepMS:{ period.read() })
        try await session.start(SessionStart(meetingID:MeetingID(),localStart:Date(timeIntervalSince1970:0),
                                             timeZoneID:"UTC",configurationID:"power-transition"))
        var events = session.events.makeAsyncIterator()
        let due = [1,3,7,8,9]
        let buffer = [Float](repeating:0.2,count:rate)
        for second in 1...9 {
            source.input.yield(.samples(startSample:(second-1)*rate,samples:buffer))
            guard due.contains(second) else { continue }
            guard case .snapshot(let update) = await events.next() else {
                Issue.record("Missing live update"); return
            }
            #expect(update.elapsedMS == second * 1_000)
        }
        guard case .complete = await terminal(session, &events) else {
            Issue.record("Power transitions interrupted the full recording"); return
        }
        #expect(await source.previews == due.map { $0 * 1_000 })
        #expect(await source.finalAudio == [Float](repeating:0.2,count:9*rate))
    }

    @Test func resumeUsesCurrentPreviewPeriod() async throws {
        for (previous, current) in [(4, 1), (1, 4), (3, 2), (2, 3), (2, 0), (1, Int.max)] {
            try await checkResume(previous: previous, current: current)
        }
    }

    private func checkResume(previous: Int, current: Int) async throws {
        let source = CadenceSource()
        let session = LocalSpeechSession.make(capture: source, assets: source, live: source,
                                              final: source, diarizer: source, stepMS: previous * 1_000,
                                              liveStepMS: { current == Int.max ? current : current * 1_000 })
        try await session.start(SessionStart(meetingID: MeetingID(), localStart: Date(timeIntervalSince1970: 0),
                                             timeZoneID: "UTC", configurationID: "power-resume"))
        await session.setPreviewVisible(false, revision: 2)
        await session.setPreviewVisible(true, revision: 4)
        await session.setPreviewVisible(false, revision: 3)
        var events = session.events.makeAsyncIterator()
        let expected = (1...8).contains(current) ? current : previous
        let count = max(previous, expected)
        let frames = [Float](repeating: 0.003, count: rate)
        // Separate taps distinguish an early wake from the correct first update.
        // Feed through both possible deadlines so a regression cannot stall the test.
        for second in 0..<count {
            source.input.yield(.samples(startSample: second * rate, samples: frames))
        }
        guard case .snapshot(let first) = await events.next() else {
            Issue.record("Missing resumed preview")
            return
        }
        #expect(first.sequence == 1)
        #expect(first.elapsedMS == expected * 1_000)
        #expect(first.micLevel == Double(frames[0]))
        await session.requestStop()
        var finished = false
        while let event = await events.next() {
            if case .terminal(_, .complete) = event { finished = true }
        }
        #expect(finished)
        #expect(await source.finalAudio == [Float](repeating: 0.003, count: count * rate))
    }

    @Test func meterAndCaptureContinueThroughASilentPause() async throws {
        let source = CadenceSource()
        let session = try await start(source)
        var events = session.events.makeAsyncIterator()
        var expected = [Float]()
        for second in 0..<13 {
            let level: Float = second < 2 ? 0.2 : second == 10 ? 0.0003 : 0
            let samples = [Float](repeating: level, count: rate)
            expected += samples
            source.input.yield(.samples(startSample: second * rate, samples: samples))
            guard case .snapshot(let snapshot) = await events.next() else {
                Issue.record("Missing meter update or spurious failure notice")
                return
            }
            #expect(snapshot.sequence == second + 1)
            #expect(snapshot.elapsedMS == (second + 1) * 1_000)
            #expect(snapshot.micLevel == Double(level))
            if (2...9).contains(second) {
                #expect(snapshot.stableText == "First.")
                #expect(snapshot.draftText.isEmpty)
            }
            if second == 10 { #expect(snapshot.draftText.contains("Soft.")) }
        }
        guard case .complete(let result) = await terminal(session, &events) else {
            Issue.record("Expected a complete final pass")
            return
        }
        let calls = await source.previews
        #expect(calls.count < 13)
        #expect(calls.contains(3_000))
        #expect(calls.contains(11_000))
        #expect(await source.finalAudio == expected)
        #expect(result.words.map(\.text) == ["First.", "Soft."])
    }

    @Test func unconfirmedSpeechRemainsVisibleForReview() async throws {
        let source = CadenceSource(.uncertain)
        let session = try await start(source)
        var events = session.events.makeAsyncIterator()
        for second in 0..<8 {
            let samples = [Float](repeating: second == 0 ? 0.2 : 0, count: rate)
            source.input.yield(.samples(startSample: second * rate, samples: samples))
            guard case .snapshot(let snapshot) = await events.next() else {
                Issue.record("Missing draft")
                return
            }
            #expect(snapshot.stableText.isEmpty)
            #expect(snapshot.draftText == "First.")
        }
        guard case .failed(.recognitionFailed, let result?) = await terminal(session, &events) else {
            Issue.record("A preview without final evidence must stay uncertain")
            return
        }
        #expect(await source.previews.count == 8)
        #expect(result.words.isEmpty)
        #expect(result.reviewItems.contains { $0.category == .unconfirmedSpeech && $0.draftReading == "First." })
    }

    @Test func failedPreviewsRetryAndNotifyOnce() async throws {
        let source = CadenceSource(.failing)
        let session = try await start(source)
        var events = session.events.makeAsyncIterator()
        for second in 0..<5 {
            source.input.yield(.samples(startSample: second * rate, samples: .init(repeating: 0, count: rate)))
            if second == 0 {
                guard case .progress(_, "liveRecognitionFailed") = await events.next() else {
                    Issue.record("Missing preview failure notice")
                    return
                }
            }
            guard case .snapshot(let snapshot) = await events.next() else {
                Issue.record("Duplicate failure notice or missing meter")
                return
            }
            #expect(snapshot.sequence == second + 1)
        }
        _ = await terminal(session, &events)
        let calls = await source.previews
        #expect(calls.prefix(3) == [1_000, 2_000, 3_000])
    }

    @Test func captureGapResetsQuietHistoryAndStaysPartial() async throws {
        let source = CadenceSource()
        let session = try await start(source)
        var events = session.events.makeAsyncIterator()
        let gap = Gap(startMS: 4_000, reason: .interruption)
        for second in 0..<7 {
            if second == 4 { source.input.yield(.gap(gap)) }
            let samples = [Float](repeating: second < 2 ? 0.2 : 0, count: rate)
            source.input.yield(.samples(startSample: second * rate, samples: samples))
            guard case .snapshot = await events.next() else {
                Issue.record("Missing update around interruption")
                return
            }
        }
        guard case .partial(_, let gaps) = await terminal(session, &events) else {
            Issue.record("A skipped preview must never hide a capture gap")
            return
        }
        #expect(gaps.contains(gap))
        #expect(await source.previews.contains(5_000))
    }

    private func background() -> [Float] {
        var seed: UInt32 = 0x6abc_18ef
        return (0..<rate).map { _ in
            seed ^= seed << 13
            seed ^= seed >> 17
            seed ^= seed << 5
            return seed & 1 == 0 ? 0.006 : -0.006
        }
    }

    @Test(arguments: [1, 2, 3])
    func ambientUpdatesHaveBoundedRetries(step: Int) {
        let noise = background()
        let snapshot = LiveSnapshot(meetingID: MeetingID(), sequence: 1, elapsedMS: 1_000,
                                    micLevel: 0.006, stableText: "", draftText: "")
        var cadence = PreviewCadence()
        var calls = [Int]()
        let window = Array(repeating: noise, count: 8).flatMap { $0 }
        for second in stride(from: step, through: 30, by: step) {
            let samples = Array(window.prefix(min(second, 8) * rate))
            if cadence.needsRecognition(samples, endSample: second * rate) {
                calls.append(second)
                cadence.observed(snapshot, empty: true)
            }
        }
        #expect(calls.prefix(2) == [step, 2 * step])
        #expect(calls.count < 30 / step)
        #expect(zip(calls, calls.dropFirst()).allSatisfy { $1 - $0 <= 4 + step - 1 })
        #expect((calls.last ?? 0) >= 30 - 4)
    }

    @Test func coalescedSpeechAndLowTonesImmediatelyResumeRecognition() {
        let noise = background()
        let snapshot = LiveSnapshot(meetingID: MeetingID(), sequence: 1, elapsedMS: 8_000,
                                    micLevel: 0.006, stableText: "", draftText: "")
        let window = Array(repeating: noise, count: 8).flatMap { $0 }
        var cadence = PreviewCadence()
        for second in 8...9 {
            let needs = cadence.needsRecognition(window, endSample: second * rate)
            #expect(needs)
            cadence.observed(snapshot, empty: true)
        }
        let suppressed = cadence.needsRecognition(window, endSample: 10 * rate)
        #expect(!suppressed)
        for level: Float in [0.0002, 0.2] {
            var copy = cadence
            var next = window
            for i in 6 * rate..<7 * rate { next[i] = level }
            let needs = copy.needsRecognition(next, endSample: 12 * rate)
            #expect(needs)
        }
        let afterLoss = cadence.needsRecognition(window, endSample: 21 * rate)
        #expect(afterLoss)
    }
}
