// Standalone Mac test only. Uses typed speech events and temporary history. Pass --model to run the local Apple model.
import Foundation
import MeetingContract
import MeetingTestSupport

@main enum AdapterTests {
    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: "adapter-test", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = MeetingHistory(directory: root)
        let privateMarker = "private-review-only"
        let product = MeetingProduct(storage: storage, engine: "Test", availability: "Test", generator: { turns in
            precondition(!turns.contains { $0.text.contains(privateMarker) }, "Review readings reached the notes generator")
            let draft = LocalBrief.Draft(overview: "The team discussed lens samples.", evidence: [1],
                                         decisions: [], open: [], tasks: [], dropped: [])
            return LocalBrief.assemble(LocalBrief.cleanTurns(turns), draft, reason: "Test excerpts")
        })
        let bridge = HandoffAdapter(product: product)
        let config = "fictional-test-2"
        var stopped = [UUID]()
        product.connect(start: { [weak bridge] id in bridge?.begin(id, configuration: config, transcriptionSetting: "English") },
                        stop: { stopped.append($0) }, clear: { [weak bridge] id in bridge?.clear(id) })

        func key(_ id: UUID) -> MeetingID { MeetingID(rawValue: id.uuidString) }
        func start() -> UUID {
            if product.phase != .idle { product.ready() }
            product.start()
            precondition(product.phase == .asking && !product.usesLegacyCount)
            let id = product.meetingID!
            product.recordingBegan(id)
            return id
        }
        func snapshot(_ id: UUID, _ seq: Int, _ stable: String, _ draft: String) {
            bridge.receive(.snapshot(.init(meetingID: key(id), sequence: seq, elapsedMS: 1_270, micLevel: 0.75,
                                           stableText: stable, draftText: draft)), id: id)
        }
        func end(_ id: UUID, _ outcome: TerminalOutcome) {
            bridge.receive(.terminal(meetingID: key(id), outcome: outcome), id: id)
        }
        let owner = SpeakerID(rawValue: "opaque-89")
        let other = SpeakerID(rawValue: "opaque-12")
        let text = "I will collect the lens samples on Monday."
        let word = Word(id: "w-nine", text: text, startMS: 240, endMS: 1_590, timingQuality: .word)
        let confirmed = Turn(id: "source-nine", startMS: 240, endMS: 1_590, wordIDs: [word.id],
                             text: text, speakerID: owner, status: .resolved)
        func record(_ id: UUID, status: TerminalStatus = .complete, revision: Int = 1, configuration: String? = nil,
                    words: [Word]? = nil, rows: [Turn]? = nil, gaps: [Gap] = [],
                    reviews: [TranscriptReviewItem] = []) -> OriginalTranscript {
            OriginalTranscript(meetingID: key(id), revision: revision, status: status, durationMS: 4_350,
                               words: words ?? [word], turns: rows ?? [confirmed], speakerIDs: [owner, other],
                               gaps: gaps, configurationID: configuration ?? config,
                               stageTimings: [.init(stage: "captureEnd", startMS: 4_300, endMS: 4_350),
                                              .init(stage: "finalASR", startMS: 4_350, endMS: 4_470)],
                               reviewItems: reviews)
        }

        let one = start()
        snapshot(one, 1, "We", " agree")
        snapshot(one, 3, "We can", "’t agree.")
        snapshot(one, 2, "stale", "")
        bridge.receive(.progress(meetingID: key(one), stage: "liveRecognitionFailed"), id: one)
        bridge.receive(.terminal(meetingID: key(UUID()), outcome: .cancelled), id: one)
        precondition(product.phase == .recording && product.draft == "We can’t agree.")
        precondition(product.seconds == 1.27 && product.meter == 0.75 && product.realTime != nil)
        product.stop()
        product.stop()
        snapshot(one, 4, "late", "")
        precondition(stopped == [one] && product.phase == .processing && product.draft == "We can’t agree.")
        let uncertain = Turn(id: "uncertain", startMS: 1_600, endMS: 2_020, text: "Check again.",
                             speakerID: other, status: .resolved, wordReviewReasons: [.draftFinalDisagreement])
        let overlap = Turn(id: "overlap", text: "Yes", status: .overlap)
        let doubt = Turn(id: "doubt", text: "Okay", speakerID: other, status: .resolved,
                         speakerReviewReasons: [.tooShortForVoiceCheck])
        let uncovered = Word(id: "w-missing", text: "Hmm")
        end(one, .complete(record(one, words: [word, uncovered], rows: [uncertain, confirmed, overlap, doubt])))
        end(one, .failed(.captureFailed, partial: nil))
        precondition(product.phase == .done && !product.isPartial && product.seconds == 4.35)
        precondition(product.record?.inputRevision == "1" && product.record?.configuration == config)
        precondition(product.record?.measurements.first == "Transcription setting · English")
        precondition(product.lines.map(\.id) == ["source-nine", "uncertain", "overlap", "doubt", "unresolved-w-missing"])
        precondition(product.lines[0].wordIDs == [word.id] && product.lines[0].person == owner.rawValue)
        precondition(product.lines[0].start == 0.24 && product.lines[0].end == 1.59)
        precondition(product.lines[1].uncertainWords && !product.lines[1].voiceUnclear)
        precondition(product.lines[2].overlap && !product.lines[2].timingKnown && product.lines[2].voiceUnclear)
        precondition(product.lines[3].sourceSpeakerID == other.rawValue && product.lines[3].person == "?")
        precondition(product.lines[4].wordIDs == [uncovered.id] && product.lines[4].voiceUnclear)
        precondition(product.details.contains { $0.contains("4300–4350") } && product.details.contains { $0.contains("interrupted") })
        for _ in 0..<100 where product.notesBusy { try await Task.sleep(for: .milliseconds(15)) }
        precondition(!product.notesBusy && product.record?.summarySources.contains(["source-nine"]) == true)
        precondition(product.notesPanel?.items.contains { $0.category == "task" && !$0.review && $0.owner == owner.rawValue } == true)
        let saved = try storage.load(one)
        precondition(saved.original == product.lines && saved.inputRevision == "1" && saved.summarySources.contains(["source-nine"]))
        print("PASS 1. Caption replacement, Stop, stale IDs, timing, immutable revision, speaker vs word uncertainty and saved citations")

        let two = start()
        bridge.clear(one)
        end(one, .cancelled)
        snapshot(two, 1, "Next", " one")
        precondition(product.draft == "Next one")
        bridge.receive(.progress(meetingID: key(two), stage: "finalising"), id: two)
        precondition(product.phase == .processing)
        let lost = Gap(startMS: 2100, reason: .inputLost)
        let recognition = Gap(reason: .recognitionFailed)
        end(two, .partial(record(two, status: .partial, gaps: [lost]), gaps: [lost, recognition]))
        precondition(product.gaps.count == 2 && product.gaps[0].contains("end unknown"))
        precondition(product.isPartial && product.lines[0].voiceUnclear && product.lines[0].uncertainWords)
        precondition(!product.notesBusy && product.notesPanel == nil)

        let three = start()
        product.stop()
        end(three, .failed(.attributionFailed, partial: record(three)))
        precondition(product.isPartial && !product.notesBusy && product.lines[0].voiceUnclear && !product.lines[0].uncertainWords)
        let four = start()
        product.stop()
        end(four, .complete(record(four, rows: [Turn(id: "only", wordIDs: [word.id], text: text, status: .unresolved)])))
        precondition(product.isPartial && !product.notesBusy && product.notesPanel == nil)
        print("PASS 2. Automatic finalization, merged gaps, review-only recovery, no invented voice or time")

        let five = start()
        snapshot(five, 1, "Not a final transcript", "")
        product.stop()
        end(five, .failed(.recognitionFailed, partial: nil))
        precondition(product.phase == .failed && product.lines.isEmpty && product.draft.isEmpty)
        let six = start()
        product.stop()
        end(six, .complete(record(six, status: .empty, words: [], rows: [])))
        precondition(product.phase == .failed && product.record == nil)
        product.ready()
        let fileID = UUID()
        let path = "fixture-file-turboQ50-hi-en-auto"
        precondition(product.beginImport(fileID, recordedAt: Date()))
        bridge.begin(fileID, configuration: path, transcriptionSetting: "Hinglish")
        end(fileID, .complete(record(fileID, status: .empty, configuration: path, words: [], rows: [])))
        precondition(product.phase == .failed && product.record == nil && product.subtitle.contains("Language"))
        let seven = start()
        end(seven, .cancelled)
        precondition(product.phase == .idle && product.meetingID == nil)
        for kind in 0..<4 {
            let id = start()
            product.stop()
            let invalid: OriginalTranscript
            switch kind {
            case 0: invalid = record(UUID())
            case 1: invalid = record(id, revision: 2)
            case 2: invalid = record(id, configuration: "wrong")
            default: invalid = record(id, words: [word, word])
            }
            end(id, .complete(invalid))
            precondition(product.phase == .failed && product.record == nil)
        }
        precondition(product.history.count == 4)
        print("PASS 3. Failure, empty, cancelled, foreign source, wrong revision or configuration and duplicate evidence IDs")

        // Subscribe before acknowledging capture, as in the app. Each take gets
        // a fresh provider, a fresh meeting ID and exactly one terminal event.
        @discardableResult func scripted(_ outcome: (UUID) -> TerminalOutcome) async throws -> UUID {
            if product.phase != .idle { product.ready() }
            product.start()
            let id = product.meetingID!
            let request = SessionStart(meetingID: key(id), localStart: Date(), timeZoneID: "Asia/Kolkata",
                                       configurationID: config)
            let session: any SpeechSession = ScriptedSpeechSession(snapshots: [
                .init(meetingID: key(id), sequence: 1, elapsedMS: 300, micLevel: 0.2, stableText: "", draftText: "First"),
                .init(meetingID: key(id), sequence: 3, elapsedMS: 900, micLevel: 0.3, stableText: "New ", draftText: privateMarker),
                .init(meetingID: key(id), sequence: 2, elapsedMS: 700, micLevel: 0.0, stableText: "", draftText: "Stale")
            ], afterStop: [
                .terminal(meetingID: key(one), outcome: .cancelled),
                .progress(meetingID: key(id), stage: "finalising"),
                .terminal(meetingID: key(id), outcome: outcome(id)),
                .terminal(meetingID: key(id), outcome: .cancelled)
            ])
            let readiness = await session.readiness()
            precondition(readiness == .ready)
            var iterator = session.events.makeAsyncIterator()
            try await session.start(request)
            product.recordingBegan(id)
            for expected in ["First", "New " + privateMarker] {
                guard let event = await iterator.next() else { throw CheckFailure.unexpectedEvidence }
                bridge.receive(event, id: id)
                precondition(product.draft == expected)
            }
            product.stop()
            await session.requestStop()
            var terminals = 0
            while let event = await iterator.next() {
                if case .terminal = event { terminals += 1 }
                bridge.receive(event, id: id)
            }
            await session.cleanup(key(id))
            precondition(terminals == 1 && product.draft.isEmpty)
            return id
        }

        let categories: [TranscriptReviewItem.Category] = [.negation, .weekday, .time, .number, .objectWord]
        let privateDraft = "  \(privateMarker) शुक्रवार नहीं\n"
        let privateFinal = "\t\(privateMarker) ७:३० "
        let reviews = categories.enumerated().map { index, category in
            TranscriptReviewItem(id: "issue-\(index)", category: category,
                recheckWindow: index == 0 ? 97..<1_073 : nil, draftReading: privateDraft,
                finalReading: index == 0 ? privateFinal : "",
                nearestTurnIDs: index == 0 ? [confirmed.id, "foreign-id", confirmed.id, uncertain.id] : ["unknown-id"])
        }
        let reviewed = try await scripted { id in
            .complete(record(id, rows: [confirmed, uncertain], reviews: reviews))
        }
        for _ in 0..<100 where product.notesBusy { try await Task.sleep(for: .milliseconds(15)) }
        precondition(product.phase == .done && !product.isPartial && product.gaps.isEmpty && !product.notesBusy)
        let evidence = try storage.load(reviewed)
        guard let preserved = evidence.reviewItems, preserved.count == reviews.count else { throw CheckFailure.unexpectedEvidence }
        precondition(preserved.map(\.id) == reviews.map(\.id) && preserved.map(\.category) == categories.map(\.rawValue))
        precondition(preserved[0].startMS == 97 && preserved[0].endMS == 1_073)
        precondition(preserved[0].nearby == [confirmed.id, uncertain.id])
        precondition(preserved.dropFirst().allSatisfy { $0.nearby.isEmpty && $0.startMS == nil && $0.endMS == nil })
        precondition(preserved.map(\.draft) == reviews.map(\.draftReading) && preserved.map(\.final) == reviews.map(\.finalReading))
        precondition(evidence.original.map(\.text) == [confirmed.text, uncertain.text])
        precondition(evidence.original.map(\.person) == [owner.rawValue, other.rawValue])
        precondition(!evidence.original[0].uncertainWords && evidence.original[1].uncertainWords)
        precondition(product.lines.map(\.text) == evidence.original.map(\.text))
        precondition(product.lines.map(\.person) == evidence.original.map(\.person))
        precondition(!product.details.contains { $0.contains(privateMarker) })
        precondition(!product.subtitle.contains(privateMarker) && product.search(privateMarker).isEmpty)
        precondition(product.notesPanel?.items.contains(where: { !$0.review && $0.category == "task" }) != true)
        product.ready()
        product.open(reviewed)
        precondition(product.reviewItems.map(\.id) == reviews.map(\.id) && !product.isPartial)
        precondition(!product.homeActions.contains { $0.meeting.id == reviewed })
        product.resolveReview(reviews[0].id)
        precondition(product.reviewItems.count == reviews.count - 1 && product.record?.reviewItems == preserved)
        product.undo()
        precondition(product.reviewItems == preserved && product.record?.original == evidence.original)

        // A localized omission should spare an unrelated promise in the same
        // complete recording. The nearby speaker remains a display label only.
        let packing = Turn(id: "packing", startMS: 2_100, endMS: 3_300, text: "I will check the packing slips Friday.",
                           speakerID: other, status: .resolved)
        let localized = TranscriptReviewItem(id: "localized", category: .negation, recheckWindow: 2_000..<3_400,
                                           draftReading: privateDraft, finalReading: "", nearestTurnIDs: [packing.id])
        let isolated = try await scripted { id in
            .complete(record(id, rows: [confirmed, packing], reviews: [localized]))
        }
        for _ in 0..<100 where product.notesBusy { try await Task.sleep(for: .milliseconds(15)) }
        precondition(!product.isPartial && !product.lines[0].uncertainWords && product.lines[1].uncertainWords)
        precondition(product.lines[1].person == other.rawValue && product.lines[1].text == packing.text)
        let active = product.homeActions.filter { $0.meeting.id == isolated }
        precondition(active.count == 1 && active[0].turnIDs == [confirmed.id])
        print("PASS 4. Scripted complete session, separate readings, stable navigation, unchanged turns, hidden draft and reopen")

        try await scripted { id in
            .partial(record(id, status: .partial, gaps: [lost], reviews: [reviews[0]]), gaps: [lost])
        }
        precondition(product.isPartial && product.gaps.count == 1 && product.reviewItems.count == 1)
        precondition(product.reviewItems.first?.nearby == [confirmed.id] && product.notesPanel == nil && !product.notesBusy)
        // A later unknown loss must override any reassuring earlier interval.
        let bounded = Gap(startMS: 2_100, endMS: 2_800, reason: .recognitionFailed)
        try await scripted { id in
            .partial(record(id, status: .partial, gaps: [bounded]), gaps: [bounded, recognition])
        }
        precondition(product.isPartial && product.gaps.count == 2)
        precondition(product.gaps.contains("Transcription interrupted · 2100–2800 ms"))
        precondition(product.lines.allSatisfy { $0.uncertainWords && $0.voiceUnclear })
        precondition(product.notesPanel == nil && !product.notesBusy)
        let historyCount = product.history.count
        let unconfirmed = TranscriptReviewItem(id: "preview", category: .unconfirmedSpeech,
                                               draftReading: privateDraft, finalReading: "")
        try await scripted { id in
            .failed(.recognitionFailed, partial: record(id, status: .partial, words: [], rows: [],
                                                        gaps: [recognition], reviews: [unconfirmed]))
        }
        precondition(product.phase == .failed && !product.subtitle.isEmpty && !product.subtitle.contains(privateMarker))
        precondition(product.reviewItems.isEmpty && product.lines.isEmpty && product.record == nil && product.notesPanel == nil)
        try await scripted { id in .complete(record(id, status: .empty, words: [], rows: [])) }
        precondition(product.phase == .failed && product.record == nil && !product.subtitle.contains(privateMarker))
        try await scripted { id in
            .complete(record(id, words: [], rows: [.init(id: "punctuation", text: "…!", speakerID: owner, status: .resolved)]))
        }
        precondition(product.phase == .failed && product.record == nil)
        try await scripted { id in .complete(record(id, reviews: [reviews[0], reviews[0]])) }
        precondition(product.phase == .failed && product.record == nil && !product.subtitle.contains(privateMarker))
        try await scripted { _ in .cancelled }
        precondition(product.phase == .idle && product.history.count == historyCount)
        // Revision 1 JSON written before v1.2 has no reviewItems key.
        let encoded = try JSONEncoder().encode(record(one))
        var old = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        old.removeValue(forKey: "reviewItems")
        let legacy = try JSONDecoder().decode(OriginalTranscript.self, from: JSONSerialization.data(withJSONObject: old))
        precondition(legacy.reviewItems.isEmpty && legacy.revision == 1)
        print("PASS 5. Scripted partial, failed without final words, empty, punctuation, cancellation, and v1.1 decoding")

        if CommandLine.arguments.contains("--model") {
            let model = MeetingProduct(storage: storage)
            let adapter = HandoffAdapter(product: model)
            model.connect(start: { [weak adapter] id in adapter?.begin(id, configuration: config) },
                          stop: { _ in }, clear: { [weak adapter] id in adapter?.clear(id) })
            model.start()
            let id = model.meetingID!
            let voices = ["A":"v.79", "B":"v.31", "C":"v.04"]
            let turns = WorksheetInput.original.enumerated().map { index, row in
                Turn(id:"line-\(index+1)", startMS:index*4000, endMS:index*4000+3500, text:row.1,
                     speakerID:SpeakerID(rawValue:voices[row.0]!), status:.resolved)
            }
            let input = OriginalTranscript(meetingID:key(id), status:.complete, durationMS:36_000,
                words:[], turns:turns, speakerIDs:["v.31","v.04","v.79"].map(SpeakerID.init(rawValue:)),
                configurationID:config)
            model.recordingBegan(id)
            model.stop()
            let before = ProcessInfo.processInfo.systemUptime
            adapter.receive(.terminal(meetingID:key(id), outcome:.complete(input)), id:id)
            for _ in 0..<2250 where model.notesBusy { try await Task.sleep(for:.milliseconds(25)) }
            guard let result = model.notesPanel, let overview = result.citedRows, !overview.isEmpty else {
                throw CheckFailure.modelOutputUnavailable
            }
            let cost = result.items.first { $0.category == "task" && $0.evidence == [3,7] }
            let quote = result.items.first { $0.category == "task" && $0.evidence == [2,5,6] }
            guard cost?.owner == "v.04", cost?.due == "Thursday 10 am",
                  quote?.owner == "v.31", quote?.due == "Monday",
                  result.items.contains(where:{ $0.category == "open" && $0.owner == nil && $0.due == nil }),
                  result.items.contains(where:{ $0.category == "decision" && $0.evidence == [4,8] }),
                  model.record?.summarySources.contains(["line-2","line-5","line-6"]) == true else {
                throw CheckFailure.unexpectedEvidence
            }
            let delta = ProcessInfo.processInfo.systemUptime - before
            model.rename("v.31",to:"Test speaker")
            model.ready()
            model.open(id)
            guard model.aliases["v.31"] == "Test speaker", model.lines.map(\.id) == turns.map(\.id),
                  model.notesPanel?.items == result.items else { throw CheckFailure.reopen }
            model.undo()
            guard model.aliases["v.31"] == nil else { throw CheckFailure.undo }
            model.delete(id)
            guard !model.history.contains(where:{ $0.id == id }) else { throw CheckFailure.delete }
            print("PASS 6. Typed events through local Apple notes, opaque speaker IDs, source links, rename, reopen, undo and deletion")
            print("Typed handoff to validated notes in seconds on Mac",delta)
        }
    }
    enum CheckFailure: Error { case modelOutputUnavailable, unexpectedEvidence, reopen, undo, delete }
}
