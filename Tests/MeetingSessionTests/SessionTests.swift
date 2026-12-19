import Foundation
import MeetingContract
import MeetingSession
import Testing

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = 500
    func advance(_ ms: Int) { lock.withLock { time += ms } }
    func now() -> Int { lock.withLock { time } }
}

private func startRequest() -> SessionStart {
    SessionStart(meetingID: MeetingID(), localStart: Date(timeIntervalSince1970: 0),
                 timeZoneID: "UTC", configurationID: "test")
}

private func draft(_ id: MeetingID, _ sequence: Int) -> LiveSnapshot {
    LiveSnapshot(meetingID: id, sequence: sequence, elapsedMS: 10, micLevel: 0.1,
                 stableText: "", draftText: "draft")
}

private func transcript(_ request: SessionStart, revision: Int = 1) -> OriginalTranscript {
    OriginalTranscript(meetingID: request.meetingID, revision: revision, status: .complete,
                       durationMS: 0, words: [Word(id: "a", text: "Monday")],
                       turns: [Turn(id: "t", wordIDs: ["a"], text: "Monday", status: .unresolved)],
                       speakerIDs: [], configurationID: request.configurationID)
}

private let tail = CaptureBuffer(startSample: 0, samples: [0.1, 0.2])

private func collected(_ session: SessionEngine) async -> [SpeechEvent] {
    var result: [SpeechEvent] = []
    for await event in session.events { result.append(event) }
    return result
}

@Test func readinessBlocksStartWithSpecificReason() async {
    let reason = SpeechFailure.missingAsset(.finalRecognition)
    let engine = SessionEngine(readiness: .unavailable(reason)) { _ in .cancelled }
    #expect(await engine.readiness() == .unavailable(reason))
    await #expect(throws: reason) { try await engine.start(startRequest()) }
    #expect(await engine.state == .ready)
}

@Test func duplicateStartsAreRejectedAndOnlyIncreasingCurrentDraftsSurvive() async throws {
    let request = startRequest()
    let id = request.meetingID
    let engine = SessionEngine(readiness: .ready, nowMS: { 0 }) { _ in .cancelled }
    try await engine.start(request)
    await #expect(throws: SpeechFailure.duplicateStart) { try await engine.start(request) }
    await #expect(throws: SpeechFailure.duplicateStart) { try await engine.start(startRequest()) }
    await engine.cleanup(MeetingID())
    #expect(await engine.state == .recording)
    await engine.publish(draft(id, 0))
    await engine.publish(draft(MeetingID(), 100))
    for number in [3, 3, 2] { await engine.publish(draft(id, number)) }
    #expect(await engine.accept(tail, meetingID: MeetingID()) == false)
    await engine.requestStop()
    await engine.publish(draft(id, 4))
    await engine.requestStop()
    await engine.cancel()
    let empty = OriginalTranscript(meetingID: id, status: .empty, durationMS: 0, words: [],
                                   turns: [], speakerIDs: [], configurationID: request.configurationID,
                                   stageTimings: [.init(stage: "capture", startMS: 0, endMS: 0)])
    #expect(await collected(engine) == [.snapshot(draft(id, 0)), .snapshot(draft(id, 3)),
                                      .terminal(meetingID: id, outcome: .complete(empty))])
    #expect(await engine.state == .terminal)
}

@Test func closeDrainsExactlyOnceAndPreservesShortTailAndOffsets() {
    var ledger = AudioBufferLedger(sampleRate: 1_000)
    let first = CaptureBuffer(startSample: 0, samples: [1, 2, 3, 4])
    let last = CaptureBuffer(startSample: 7, samples: [5])
    #expect(ledger.accept(first) == true)
    #expect(ledger.accept(first) == false)
    #expect(ledger.accept(CaptureBuffer(startSample: 2, samples: [3, 4])) == false)
    #expect(ledger.accept(CaptureBuffer(startSample: 4, samples: [])) == false)
    #expect(ledger.accept(last) == true)
    #expect(ledger.durationMS == 8)
    #expect(ledger.gaps == [Gap(startMS: 4, endMS: 7, reason: .bufferLoss)])
    #expect(ledger.closeAndDrain() == [first, last])
    #expect(ledger.accept(CaptureBuffer(startSample: 8, samples: [6])) == false)
    #expect(ledger.closeAndDrain().isEmpty)
}

@Test func stopRacesDrainOnceAndRetainLastWordEvenWithinOneMillisecond() async throws {
    let request = startRequest()
    let id = request.meetingID
    let (calls, receiver) = AsyncStream<CapturedAudio>.makeStream()
    let last = CaptureBuffer(startSample: 2, samples: [0.3])
    let engine = SessionEngine(readiness: .ready, nowMS: { 500 }) { capture in
        receiver.yield(capture)
        return .complete(transcript(capture.request))
    }
    try await engine.start(request)
    #expect(await engine.accept(tail, meetingID: id))
    #expect(await engine.accept(last, meetingID: id))
    await withTaskGroup(of: Void.self) { tasks in
        for _ in 0..<8 { tasks.addTask { await engine.requestStop() } }
    }
    #expect(await engine.accept(CaptureBuffer(startSample: 3, samples: [1]), meetingID: id) == false)
    let events = await collected(engine)
    receiver.finish()
    var batches: [CapturedAudio] = []
    for await batch in calls { batches.append(batch) }
    #expect(batches.count == 1)
    #expect(batches.first?.buffers == [tail, last])
    #expect(events.count == 2)
    guard case .terminal(id, .complete(let result)) = events.last else {
        Issue.record("Missing complete transcript")
        return
    }
    #expect(result.status == .complete)
    #expect(result.words.map(\.text) == ["Monday"])
}

@Test func knownAndOpenInterruptionsSurviveFinalization() async throws {
    let clock = Clock()
    let request = startRequest()
    let id = request.meetingID
    let engine = SessionEngine(readiness: .ready, nowMS: { clock.now() }) { capture in
        clock.advance(200)
        return .complete(transcript(capture.request))
    }
    try await engine.start(request)
    await engine.accept(tail, meetingID: id)
    await engine.interrupt(MeetingID())
    clock.advance(10)
    await engine.interrupt(id)
    clock.advance(20)
    await engine.interrupt(id)
    await engine.resume(id)
    clock.advance(10)
    await engine.interrupt(id)
    clock.advance(10)
    await engine.requestStop()
    let events = await collected(engine)
    guard case .terminal(id, .partial(let result, let gaps)) = events.last else {
        Issue.record("Interruption was hidden")
        return
    }
    #expect(result.durationMS == 50)
    #expect(result.stageTimings == [.init(stage: "capture", startMS: 0, endMS: 50)])
    #expect(result.status == .partial)
    #expect(result.turns == transcript(request).turns)
    #expect(result.gaps == gaps)
    #expect(gaps == [Gap(startMS: 10, endMS: 30, reason: .interruption),
                     Gap(startMS: 40, reason: .interruption)])
}

@Test func cleanupDuringFinalizationInvalidatesLateCallbacks() async throws {
    let request = startRequest()
    let id = request.meetingID
    let (started, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
    let engine = SessionEngine(readiness: .ready) { capture in
        await withCheckedContinuation { signal.yield($0) }
        return .complete(transcript(capture.request))
    }
    try await engine.start(request)
    await engine.accept(tail, meetingID: id)
    await engine.requestStop()
    var iterator = started.makeAsyncIterator()
    let resume = await iterator.next()
    #expect(await engine.state == .finalising)
    await #expect(throws: SpeechFailure.duplicateStart) { try await engine.start(startRequest()) }
    await engine.publish(draft(id, 1))
    let cleaning = Task { await engine.cleanup(id) }
    let output = await collected(engine)
    resume?.resume()
    await cleaning.value
    await engine.cleanup(id)
    await engine.cancel()
    await engine.publish(draft(id, 2))
    await #expect(throws: SpeechFailure.duplicateStart) { try await engine.start(request) }
    #expect(output == [.progress(meetingID: id, stage: "finalising"),
                       .terminal(meetingID: id, outcome: .cancelled)])
    #expect(await engine.state == .terminal)
}

@Test func cancellationAndFreshMeetingHaveIndependentStreams() async throws {
    let first = startRequest()
    let second = startRequest()
    let old = SessionEngine(readiness: .ready) { _ in .cancelled }
    try await old.start(first)
    await old.accept(tail, meetingID: first.meetingID)
    await old.cancel()
    await old.requestStop()
    #expect(await collected(old) == [.terminal(meetingID: first.meetingID, outcome: .cancelled)])
    let fresh = SessionEngine(readiness: .ready, nowMS: { 0 }) { _ in .cancelled }
    try await fresh.start(second)
    await fresh.publish(draft(first.meetingID, 100))
    await fresh.requestStop()
    let events = await collected(fresh)
    #expect(events.count == 1)
    guard case .terminal(second.meetingID, .complete(let empty)) = events.first else {
        Issue.record("Fresh meeting did not complete")
        return
    }
    #expect(empty.status == .empty && empty.words.isEmpty && empty.turns.isEmpty)
}

@Test func rejectMismatchedFinalEvidenceAndPreserveLocalStageFailure() async throws {
    let start = startRequest()
    let failure = TerminalOutcome.failed(.recognitionFailed, partial: nil)
    for outcome in [TerminalOutcome.complete(transcript(startRequest())),
                    .complete(transcript(start, revision: 0)), failure] {
        let engine = SessionEngine(readiness: .ready) { _ in outcome }
        try await engine.start(start)
        await engine.accept(tail, meetingID: start.meetingID)
        await engine.requestStop()
        let events = await collected(engine)
        #expect(events.last == .terminal(meetingID: start.meetingID, outcome: failure))
    }
}

@Test func failedAttributionKeepsUsableWordsAsPartial() async throws {
    let start = startRequest()
    let engine = SessionEngine(readiness: .ready) { capture in
        .failed(.attributionFailed, partial: transcript(capture.request))
    }
    try await engine.start(start)
    await engine.accept(tail, meetingID: start.meetingID)
    await engine.requestStop()
    let events = await collected(engine)
    guard case .terminal(start.meetingID, .partial(let partial, let gaps)) = events.last else {
        Issue.record("Lost partial data")
        return
    }
    #expect(partial.words == transcript(start).words)
    #expect(gaps == [Gap(reason: .attributionFailed)])
}

@Test func finalizerEchoingCaptureGapDoesNotDuplicateIt() async throws {
    let start = startRequest()
    let engine = SessionEngine(readiness: .ready, sampleRate: 1_000, nowMS: { 100 }) { capture in
        .partial(transcript(capture.request), gaps: capture.gaps)
    }
    try await engine.start(start)
    await engine.accept(CaptureBuffer(startSample: 10, samples: [0.2]), meetingID: start.meetingID)
    await engine.requestStop()
    let events = await collected(engine)
    guard case .terminal(start.meetingID, .partial(let result, let gaps)) = events.last else {
        Issue.record("Missing sample discontinuity")
        return
    }
    #expect(result.durationMS == 11)
    #expect(result.gaps == gaps)
    #expect(gaps == [Gap(startMS: 0, endMS: 10, reason: .bufferLoss)])
}

@Test func interruptionSurvivesForeignTerminalPayload() async throws {
    let start = startRequest()
    let engine = SessionEngine(readiness: .ready, nowMS: { 100 }) { _ in
        .complete(transcript(startRequest()))
    }
    try await engine.start(start)
    await engine.accept(tail, meetingID: start.meetingID)
    await engine.interrupt(start.meetingID)
    await engine.requestStop()
    let events = await collected(engine)
    guard case .terminal(start.meetingID, .failed(.recognitionFailed, let partial?)) = events.last else {
        Issue.record("Missing local failure evidence")
        return
    }
    #expect(partial.meetingID == start.meetingID)
    #expect(partial.words.isEmpty && partial.turns.isEmpty)
    #expect(partial.gaps == [Gap(startMS: 0, reason: .interruption)])
}

private func deliver(_ make: @escaping @Sendable (SessionStart) -> TerminalOutcome) async throws -> TerminalOutcome {
    let clock = Clock()
    let request = startRequest()
    let engine = SessionEngine(readiness: .ready, sampleRate: 1_000, nowMS: { clock.now() }) {
        make($0.request)
    }
    try await engine.start(request)
    await engine.accept(CaptureBuffer(startSample: 0, samples: Array(repeating: 0.1, count: 100)),
                        meetingID: request.meetingID)
    clock.advance(98)
    await engine.requestStop()
    let events = await collected(engine)
    let outcomes = events.compactMap { event -> TerminalOutcome? in
        guard case .terminal(request.meetingID, let outcome) = event else { return nil }
        return outcome
    }
    #expect(outcomes.count == 1)
    return try #require(outcomes.first)
}

@Test("H-C1-1") func H_C1_1_uncoveredWord() async throws {
    let word = Word(id: "w", text: "हाँ", startMS: 10, endMS: 60, timingQuality: .word)
    let outcome = try await deliver {
        .complete(OriginalTranscript(meetingID: $0.meetingID, status: .complete, durationMS: 100,
                                     words: [word], turns: [], speakerIDs: [], configurationID: $0.configurationID))
    }
    guard case .complete(let result) = outcome else {
        Issue.record("Expected explicit unresolved turn")
        return
    }
    let turn = try #require(result.turns.first)
    #expect(turn.wordIDs == [word.id])
    #expect(turn.text == word.text)
    #expect(turn.startMS == word.startMS && turn.endMS == word.endMS)
    #expect(turn.status == .unresolved && turn.speakerID == nil)
    #expect(turn.speakerReviewReasons == [.insufficientEvidence])
}

@Test("H-C1-2") func H_C1_2_failedWithoutWords() async throws {
    let gaps = [Gap(startMS: 20, endMS: 90, reason: .recognitionFailed)]
    let outcome = try await deliver {
        let evidence = OriginalTranscript(meetingID: $0.meetingID, status: .partial, durationMS: 100,
            words: [], turns: [], speakerIDs: [], gaps: gaps, configurationID: $0.configurationID)
        return .failed(.recognitionFailed, partial: evidence)
    }
    guard case .failed(.recognitionFailed, let evidence?) = outcome else {
        Issue.record("Missing specific failure with gap evidence")
        return
    }
    #expect(evidence.gaps == gaps)
    #expect(evidence.words.isEmpty && evidence.turns.isEmpty)
}

@Test("H-C1-3") func H_C1_3_authoritativeCapture() async throws {
    let stages = [StageTiming(stage: "capture", startMS: 0, endMS: 98),
                  StageTiming(stage: "ASR", startMS: 98, endMS: 120)]
    let outcome = try await deliver {
        let source = transcript($0)
        return .complete(OriginalTranscript(meetingID: $0.meetingID, status: .complete, durationMS: 100,
            words: source.words, turns: source.turns, speakerIDs: [], configurationID: $0.configurationID,
            stageTimings: stages))
    }
    guard case .complete(let result) = outcome else {
        Issue.record("Unexpected failure")
        return
    }
    #expect(result.durationMS == 100)
    #expect(result.stageTimings == stages)
}

@Test("H-C1-4", arguments: [AttributionStatus.overlap, .unresolved])
func H_C1_4_decodeSpeaker(_ status: AttributionStatus) throws {
    let turn = Turn(id: "t", text: "no", speakerID: SpeakerID(rawValue: "voice"), status: .resolved)
    let data = try JSONEncoder().encode(turn)
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json["status"] = status.rawValue
    let decoded = try JSONDecoder().decode(Turn.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.status == status)
    #expect(decoded.speakerID == nil)
    #expect(decoded.overlap == (status == .overlap))
    #expect(decoded.speakerReviewReasons == (status == .overlap ? [.overlap] : [.insufficientEvidence]))
}

@Test("H-C1-5") func H_C1_5_stableTimeline() async throws {
    let ids = ["late", "u", "z", "a"]
    let expected = ["z", "u", "a", "late"]
    let words = zip(ids, [80, nil, 0, 0]).map { Word(id: $0, text: $0, startMS: $1) }
    let turns = words.map { Turn(id: $0.id, startMS: $0.startMS, wordIDs: [$0.id],
                                 text: $0.text, status: .unresolved) }
    let outcome = try await deliver {
        .complete(OriginalTranscript(meetingID: $0.meetingID, status: .complete, durationMS: 100,
            words: words, turns: turns, speakerIDs: [], configurationID: $0.configurationID))
    }
    guard case .complete(let result) = outcome else {
        Issue.record("Unexpected failure")
        return
    }
    #expect(result.words.map(\.id) == expected)
    #expect(result.turns.flatMap(\.wordIDs) == expected)

    let data = try JSONEncoder().encode(result)
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let emitted = try JSONEncoder().encode(turns)
    var raw = try #require(JSONSerialization.jsonObject(with: emitted) as? [[String: Any]])
    raw[0]["startMS"] = 200
    json["turns"] = raw
    json["words"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(words))
    let decoded = try JSONDecoder().decode(OriginalTranscript.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.turns.map(\.id) == expected)
    #expect(decoded.words.map(\.id) == expected)
}

@Test("H2-C1-6") func H2_C1_6_normalizeEvidence() async throws {
    let noGap = try await deliver { .partial(transcript($0), gaps: []) }
    guard case .partial(let t, let gaps) = noGap else {
        Issue.record("Usable partial became a failure")
        return
    }
    #expect(t.gaps == gaps && gaps == [Gap(reason: .recognitionFailed)])
    let loss = Gap(startMS: 20, reason: .inputLost)
    let noText = try await deliver {
        .partial(OriginalTranscript(meetingID: $0.meetingID, status: .partial, durationMS: 100,
            words: [], turns: [], speakerIDs: [], configurationID: $0.configurationID), gaps: [loss])
    }
    guard case .failed(.captureFailed, let evidence?) = noText else {
        Issue.record("Textless input loss was treated as speech")
        return
    }
    #expect(evidence.gaps == [loss])
}

@Test func H2_C1_8_recoverMalformedFinalizer() async throws {
    let outcome = try await deliver {
        .complete(OriginalTranscript(meetingID: $0.meetingID, status: .complete, durationMS: 100,
            words: [Word(id: "same", text: "one"), Word(id: "same", text: "two", timingQuality: .word)],
            turns: [Turn(id: "source", wordIDs: ["same"], text: "one two", status: .unresolved)],
            speakerIDs: [], configurationID: $0.configurationID,
            reviewItems: [.init(id: "local", category: .objectWord, draftReading: "three", finalReading: "",
                                nearestTurnIDs: ["missing"])]))
    }
    guard case .partial(let t, let gaps) = outcome else { Issue.record("Invalid terminal"); return }
    #expect(t.words.map(\.text) == ["one", "two"])
    #expect(t.words.last?.timingQuality == .unknown)
    #expect(Set(t.words.map(\.id)).count == 2)
    #expect(t.turns.flatMap(\.wordIDs) == t.words.map(\.id))
    #expect(t.turns.allSatisfy { $0.status == .unresolved })
    #expect(t.reviewItems.first?.draftReading == "three")
    #expect(t.reviewItems.first?.nearestTurnIDs == [])
    #expect(t.gaps == gaps && gaps == [Gap(reason: .attributionFailed)])
}
