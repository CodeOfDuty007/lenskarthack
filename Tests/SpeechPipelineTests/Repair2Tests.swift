import Foundation
import MeetingContract
import SpeechPipeline
import Testing

private func token(_ text: String, _ start: Int) -> RecognizedToken {
    RecognizedToken(text: text, startMS: start, endMS: start + 90, timing: .word)
}

private struct Take: AudioCaptureSource, ModelAssetCatalog, LiveRecognizer, FinalRecognizer, SpeakerDiarizer {
    enum Fault { case none, diarization, prefix, preview }
    let fault: Fault
    let final: [RecognizedToken]
    let draft: [RecognizedToken]
    let stream: AsyncStream<CaptureEvent>
    let input: AsyncStream<CaptureEvent>.Continuation

    init(_ fault: Fault = .none,
         final: [RecognizedToken] = [token("Ready?", 0), token("Next.", 400), token("Tuesday.", 600)],
         draft: [RecognizedToken] = [token("Ready?", 0), token("nahi.", 200), token("Next.", 400), token("Sunday.", 600)]) {
        self.fault = fault
        self.final = final
        self.draft = draft
        (stream, input) = AsyncStream.makeStream()
    }

    func readiness() async -> SpeechReadiness { .ready }
    func url(for asset: SpeechAsset) -> URL? { nil }
    func start() async throws -> AsyncStream<CaptureEvent> { stream }
    func stop() async { input.finish() }
    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        if fault == .preview { throw SpeechFailure.recognitionFailed }
        return draft
    }
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        if fault == .prefix { throw PartialRecognitionFailure(tokens: final) }
        return final
    }
    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        if fault == .diarization { throw SpeechFailure.attributionFailed }
        return [0, 400, 600].map { .init(localSpeaker: "v", startMS: $0, endMS: $0 + 90) }
    }

    func run(stage: (any TranscriptStage)? = nil, trace: RunTrace? = nil) async throws -> (TerminalOutcome, [LiveSnapshot]) {
        let captions = DefaultCaptionStage()
        let session = LocalSpeechSession(capture: self, assets: self, live: self, final: self, diarizer: self,
            captions: captions, transcript: stage ?? DefaultTranscriptStage(captions: captions), trace: trace, nowMS: { 0 })
        try await session.start(SessionStart(meetingID: MeetingID(), localStart: Date(timeIntervalSince1970: 0),
                                             timeZoneID: "UTC", configurationID: "fiction"))
        var iterator = session.events.makeAsyncIterator()
        input.yield(.samples(startSample: 0, samples: Array(repeating: 0.25, count: 16_000)))
        var snapshots: [LiveSnapshot] = []
        if case .snapshot(let s) = await iterator.next() { snapshots.append(s) }
        await session.requestStop()
        while let event = await iterator.next() {
            switch event {
            case .snapshot(let s): snapshots.append(s)
            case .terminal(_, let result): return (result, snapshots)
            case .progress: continue
            }
        }
        throw SpeechFailure.captureFailed
    }
}

private func items(_ t: OriginalTranscript) throws -> [[String: Any]] {
    let data = try JSONEncoder().encode(t)
    let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    return try #require(json["reviewItems"] as? [[String: Any]])
}

@Test("H2-C1-1") func H2_C1_1_unanchoredClause() async throws {
    guard case .complete(let t) = try await Take().run().0 else {
        Issue.record("Missing final transcript")
        return
    }
    #expect(t.words.map(\.text) == ["Ready?", "Next.", "Tuesday."])
    let item = try #require(items(t).first)
    #expect(item["category"] as? String == "negation")
    #expect(item["draftReading"] as? String == "nahi.")
    #expect(item["finalReading"] as? String == "")
    #expect(item["speakerID"] == nil)
    #expect(t.reviewItems.first?.recheckWindow == 0..<1000)
    #expect(t.turns.last?.wordReviewReasons.contains(.draftFinalDisagreement) == true)
    let encoded = try JSONEncoder().encode(t)
    let restored = try JSONDecoder().decode(OriginalTranscript.self, from: encoded)
    #expect(restored == t)
    var legacy = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
    legacy.removeValue(forKey: "reviewItems")
    let old = try JSONDecoder().decode(OriginalTranscript.self, from: JSONSerialization.data(withJSONObject: legacy))
    #expect(old.reviewItems.isEmpty && old.words == t.words && old.turns == t.turns)
    guard case .complete(let replay) = try await Take().run().0 else { Issue.record("Missing replay"); return }
    #expect(replay.reviewItems == t.reviewItems)
    #expect(item["nearestTurnIDs"] as? [String] == Array(t.turns.prefix(2).map(\.id)))
}

@Test("H2-C1-2", arguments: [Take.Fault.diarization, .prefix])
private func H2_C1_2_recoveredComparison(_ fault: Take.Fault) async throws {
    guard case .partial(let t, let gaps) = try await Take(fault).run().0 else {
        Issue.record("Missing recovered text")
        return
    }
    #expect(t.gaps == gaps)
    #expect(t.turns.allSatisfy { $0.status == .unresolved && $0.speakerID == nil })
    #expect(t.turns.last?.wordReviewReasons.contains(.draftFinalDisagreement) == true)
    #expect(try items(t).first?["category"] as? String == "negation")
}

@Test("H2-C1-3") func H2_C1_3_unconfirmedSpeech() async throws {
    let trace = RunTrace(build: 1, revision: "abcdef0", nowMS: { 0 })
    let (result, snapshots) = try await Take(final: []).run(trace: trace)
    guard case .failed(.recognitionFailed, let t?) = result else {
        Issue.record("Live speech was reported as silence")
        return
    }
    #expect(t.words.isEmpty && t.turns.isEmpty && t.speakerIDs.isEmpty)
    #expect(t.gaps == [Gap(reason: .recognitionFailed)])
    let review = try #require(t.reviewItems.first { $0.category == .unconfirmedSpeech })
    let preview = try #require(snapshots.first)
    #expect(review.draftReading == preview.stableText + preview.draftText)
    #expect(review.finalReading.isEmpty && review.nearestTurnIDs.isEmpty)
    #expect(trace.snapshot().disputes?["unconfirmedSpeech"] == 1)
    #if DEBUG || DEVICE_KIT
    let diagnostic = String(decoding: try JSONEncoder().encode(trace.snapshot()), as: UTF8.self)
    #expect(!diagnostic.contains("nahi") && !diagnostic.contains("draftReading"))
    #endif
}

@Test("H2-C1-4") func H2_C1_4_orderAndPrecision() async throws {
    let unknown = RecognizedToken(text: "b", timing: .word)
    for start in [0, 200, -200] {
        let words = [Word(id: "a", text: "a", startMS: max(0, -start)), Word(id: "b", text: "b"),
                     Word(id: "c", text: "c", startMS: max(0, start))]
        let turns = [words[0], words[2]].map {
            Turn(id: $0.id, startMS: $0.startMS, wordIDs: [$0.id], text: $0.text, status: .unresolved)
        }
        let parts = TranscriptParts(words: words, turns: turns, speakerIDs: [])
        #expect(parts.words.map(\.id) == (start < 0 ? ["c", "b", "a"] : ["a", "b", "c"]))
        #expect(parts.turns.flatMap(\.wordIDs) == parts.words.map(\.id))
    }
    let tokens = [token("late", 600), RecognizedToken(text: "early", startMS: 100, endMS: 200,
                                                       timing: .segment), unknown]
    guard case .partial(let t, _) = try await Take(.diarization, final: tokens, draft: []).run().0 else {
        Issue.record("Missing partial")
        return
    }
    #expect(t.words.map(\.text) == ["early", "late", "b"])
    #expect(t.words.map(\.timingQuality) == [.segment, .word, .unknown])
    #expect(t.turns.flatMap(\.wordIDs) == t.words.map(\.id))
}

@Test("H2-C1-5") func H2_C1_5_punctuationIsEmpty() async throws {
    let take = Take(final: [token(" \n", 0), token("...?!।", 400)], draft: [])
    guard case .complete(let t) = try await take.run().0 else {
        Issue.record("Expected no speech")
        return
    }
    #expect(t.status == .empty)
    #expect(t.words.isEmpty && t.turns.isEmpty && t.speakerIDs.isEmpty)
}

private enum BrokenStage: CaseIterable, TranscriptStage {
    case words, turns, reference, speaker, review, thrown
    func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                  segments: [DiarizationSegment]) async throws -> TranscriptParts {
        if self == .thrown { throw SpeechFailure.attributionFailed }
        let words = tokens.enumerated().map { index, token in
            Word(id: self == .words ? "w" : "w\(index)", text: token.text,
                 startMS: token.startMS, endMS: token.endMS, timingQuality: token.timing)
        }
        let turns = words.enumerated().map { index, word in
            Turn(id: self == .turns ? "t" : "t\(index)", startMS: word.startMS, endMS: word.endMS,
                 wordIDs: self == .reference ? [word.id, "absent"] : [word.id], text: word.text,
                 speakerID: self == .speaker ? SpeakerID(rawValue: "unknown") : nil,
                 status: self == .speaker ? .resolved : .unresolved)
        }
        let item = TranscriptReviewItem(id: "extra", category: .number, draftReading: "one",
                                        finalReading: "", nearestTurnIDs: ["absent"])
        return TranscriptParts(words: words, turns: turns, speakerIDs: [],
                               reviewItems: self == .review ? [item] : [])
    }
}

@Test("H2-C1-8", arguments: BrokenStage.allCases)
private func H2_C1_8_validateLinks(_ stage: BrokenStage) async throws {
    guard case .partial(let t, let gaps) = try await Take().run(stage: stage).0 else {
        Issue.record("Accepted broken evidence")
        return
    }
    #expect(t.words.map(\.text) == ["Ready?", "Next.", "Tuesday."])
    #expect(t.turns.allSatisfy { $0.status == .unresolved })
    #expect(t.gaps == gaps && gaps.contains(Gap(reason: .attributionFailed)))
    #expect(t.reviewItems.map(\.category) == [.negation])
    #expect(t.turns.last?.wordReviewReasons == [.draftFinalDisagreement])
    #expect(Set(t.turns.map(\.id)).isSuperset(of: t.reviewItems.flatMap(\.nearestTurnIDs)))
}

#if os(macOS)
private func source(_ path: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
}

/// Source guard only. AVFoundation route behaviour requires a device.
@Test("H2-C1-9") func H2_C1_9_freshConverterOnReinstall() throws {
    let file = try source("Sources/SpeechEnginesIOS/Capture/MicrophoneCaptureSource.swift")
    let install = try #require(file.components(separatedBy: "private func installTap").last?
        .components(separatedBy: "private func observeChanges").first)
    #expect(!install.contains("if tap == nil"))
    #expect(!install.contains("tap.format.isEqual(format) else { throw"))
    #expect(install.contains("try ConvertingTap(format: format"))
    #expect(file.contains("output.yield(.gap(Gap(startMS: start / 16, endMS: nextSample / 16"))
}
#endif

@Test("H2-C1-10") func H2_C1_10_testProductAndMic() async throws {
    #if os(macOS)
    let manifest = try source("Package.swift")
    #expect(manifest.contains(".library(name: \"MeetingTestSupport\", targets: [\"MeetingTestSupport\"])"))
    #endif
    let (outcome, snapshots) = try await Take(.preview).run()
    guard case .complete = outcome else { Issue.record("Failed final"); return }
    #expect(snapshots.first?.micLevel == 0.25)
    #expect(snapshots.first?.elapsedMS == 1000)
}
