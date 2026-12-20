import Foundation
import MeetingContract

/// The host owns one speech session and its event consumer. This adapter only
/// forwards that session's replacement captions and immutable revision one.
@MainActor
final class HandoffAdapter {
    private let product: MeetingProduct
    private var active: UUID?
    private struct Configuration {
        let id: String
        let transcriptionSetting: String?
    }
    private var configuration: Configuration?
    private var previewInterrupted = false

    #if os(iOS) || BUDDY_VOICE_TESTS
    private let voices: VoiceMemory
    init(product: MeetingProduct, voices: VoiceMemory? = nil) {
        self.product = product
        self.voices = voices ?? .shared
    }
    #else
    init(product: MeetingProduct) { self.product = product }
    #endif

    func begin(_ id: UUID, configuration: String? = nil, transcriptionSetting: String? = nil) {
        guard product.meetingID == id, [.asking, .recording, .processing].contains(product.phase) else { return }
        #if os(iOS) || BUDDY_VOICE_TESTS
        voices.begin(id)
        #endif
        active = id
        self.configuration = configuration.map { Configuration(id: $0, transcriptionSetting: transcriptionSetting) }
        previewInterrupted = false
    }

    func clear(_ id: UUID, keepVoiceSamples: Bool = false) {
        guard active == id else { return }
        #if os(iOS) || BUDDY_VOICE_TESTS
        if !keepVoiceSamples { voices.discardTemp(for: id) }
        #endif
        active = nil
        configuration = nil
        previewInterrupted = false
    }

    func receive(_ event: SpeechEvent, id: UUID) {
        guard id == active, id == product.meetingID, event.meetingID.rawValue == id.uuidString else { return }
        switch event {
        case .snapshot(let snapshot):
            // B guards monotonic sequence and elapsed time, and freezes on Stop.
            // A has already inserted the correct spaces and punctuation.
            product.display(id, sequence: snapshot.sequence, seconds: Double(snapshot.elapsedMS) / 1_000,
                            level: Float(snapshot.micLevel), caption: snapshot.stableText + snapshot.draftText)
        case .progress(_, let stage):
            if stage == "liveRecognitionFailed" {
                // Capture and the final decoder are still running independently.
                previewInterrupted = true
            } else if stage == "finalising" {
                product.processing(id, message: "Finishing the transcript…")
            }
        case .terminal(_, let outcome):
            // Invalidate before invoking product callbacks, including cancellation.
            let expected = configuration
            let interrupted = previewInterrupted
            clear(id, keepVoiceSamples: true)
            #if os(iOS) || BUDDY_VOICE_TESTS
            defer {
                if (product.phase != .done && !product.preparingTranscript) || product.isPartial {
                    voices.discardTemp(for: id)
                }
            }
            #endif
            switch outcome {
            case .cancelled:
                product.cancelled(id)
            case .failed(let failure, nil):
                product.fail(id, reason: Self.problem(failure))
            case .failed(let failure, let source?):
                publish(source, id: id, expected: expected, previewInterrupted: interrupted,
                        partial: true, failure: failure)
            case .partial(let source, let gaps):
                publish(source, id: id, expected: expected, previewInterrupted: interrupted,
                        partial: true, reported: gaps)
            case .complete(let source):
                publish(source, id: id, expected: expected, previewInterrupted: interrupted,
                        partial: false)
            }
        }
    }

    private func publish(_ source: OriginalTranscript, id: UUID, expected: Configuration?, previewInterrupted: Bool,
                         partial: Bool, reported: [Gap] = [], failure: SpeechFailure? = nil) {
        guard source.meetingID.rawValue == id.uuidString, source.revision == 1,
              expected == nil || expected?.id == source.configurationID,
              !source.configurationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              source.durationMS >= 0 else {
            product.fail(id, reason: "Couldn’t verify this recording’s transcript.")
            return
        }
        var gaps = source.gaps
        for gap in reported where !gaps.contains(gap) { gaps.append(gap) }
        var messages = gaps.map(Self.describe)
        if let failure, !messages.contains(Self.problem(failure)) { messages.append(Self.problem(failure)) }
        guard source.status != .empty, source.turns.contains(where: { Self.hasSpeech($0.text) }) else {
            // A preview can survive as private review evidence without any usable
            // final words. Never interpolate readings into an error or a note.
            if source.reviewItems.contains(where: { $0.category == .unconfirmedSpeech }) {
                product.fail(id, reason: "Speech was detected, but the final transcript couldn’t be confirmed. Please record again.")
            } else if let failure {
                product.fail(id, reason: Self.problem(failure))
            } else {
                product.fail(id, reason: messages.first.map { $0 + ". No speech could be recovered." }
                             ?? (source.configurationID.contains("-file-")
                                ? "No clear speech was found in this file. Check Ledger’s Settings → Language, then import again or choose another recording."
                                : "No clear speech was found. Check Ledger’s Settings → Language and try recording closer to the microphone."))
            }
            return
        }
        // OriginalTranscript creates unresolved turns for any uncovered words.
        // Reject ambiguous source references rather than relabelling or reindexing.
        let words = Set(source.words.map(\.id))
        let references = source.turns.flatMap(\.wordIDs)
        guard words.count == source.words.count, !words.contains(""),
              references.count == words.count, Set(references) == words else {
            product.fail(id, reason: "Transcript word references were incomplete.")
            return
        }
        // Recheck terminal metadata independently. A missing or malformed
        // recognition interval makes it unsafe to trust any recovered row.
        // Deduplicating a second copy from the event must not hide a
        // malformed list of intervals within the report itself.
        let validReport = reported == source.gaps || Self.recognitionSpans(reported, durationMS: source.durationMS) != nil
        let failedSpans = validReport ? Self.recognitionSpans(gaps, durationMS: source.durationMS) : nil
        let unspecified = failure == nil && gaps.isEmpty && (partial || source.status == .partial)
        func needsReview(_ turn: Turn) -> Bool {
            guard !unspecified, failure != .recognitionFailed, let failedSpans else { return true }
            guard !failedSpans.isEmpty else { return false }
            guard let start = turn.startMS, let end = turn.endMS,
                  start >= 0, start < end, end <= source.durationMS else { return true }
            return failedSpans.contains { $0.overlaps(start..<end) }
        }
        let unlabelled = failure == .attributionFailed || gaps.contains { $0.reason == .attributionFailed }
        let rows = source.turns.map { turn -> ReviewLine in
            let recovered = needsReview(turn)
            let sourceID = ReviewLine.identity(turn.speakerID?.rawValue)
            let overlap = turn.overlap || turn.status == .overlap || turn.speakerReviewReasons.contains(.overlap)
            let unclearVoice = recovered || unlabelled || sourceID == nil || overlap || turn.status != .resolved ||
                !turn.speakerReviewReasons.isEmpty
            let unclearWords = recovered || !turn.wordReviewReasons.isEmpty
            var reasons = [String]()
            if overlap { reasons.append("Overlapping voices") }
            else if unclearVoice { reasons.append("Confirm speaker") }
            if turn.wordReviewReasons.contains(.draftFinalDisagreement) { reasons.append("Draft and final wording differ") }
            else if unclearWords { reasons.append("Check wording") }
            return ReviewLine(id: turn.id, start: turn.startMS.map { Double($0) / 1_000 },
                              end: turn.endMS.map { Double($0) / 1_000 }, text: turn.text,
                              person: unclearVoice ? nil : sourceID, sourceSpeakerID: sourceID, overlap: overlap,
                              uncertainWords: unclearWords, reviewReason: reasons.isEmpty ? nil : reasons.joined(separator: " · "),
                              wordIDs: turn.wordIDs,
                              decoderWarning: !recovered && turn.wordReviewReasons.contains(.unclearWords))
        }
        if !rows.contains(where: { !$0.voiceUnclear && Self.hasSpeech($0.text) }) && messages.isEmpty {
            messages.append("No speakers could be confirmed. Check the transcript.")
        }
        // These readings are separate from both the ordered turns and their
        // attribution. Nearby IDs are navigation hints, never speaker evidence.
        let turnIDs = Set(rows.map(\.id))
        let reviews = source.reviewItems.map { item -> SpeechReview in
            var seen = Set<String>()
            let nearby = item.nearestTurnIDs.filter { turnIDs.contains($0) && seen.insert($0).inserted }
            let window = item.recheckWindow.flatMap { $0.lowerBound >= 0 && !$0.isEmpty ? $0 : nil }
            return SpeechReview(id: item.id, category: item.category.rawValue,
                                startMS: window?.lowerBound, endMS: window?.upperBound,
                                draft: item.draftReading, final: item.finalReading, nearby: nearby)
        }
        var measurements = source.stageTimings.compactMap(Self.measurement)
        // Preserve the selected mode from this meeting. Automatic does not identify
        // a detected language, and reopening a meeting must not consult today's setting.
        if let setting = expected?.transcriptionSetting {
            measurements.insert("Transcription setting · \(setting)", at: 0)
        }
        if previewInterrupted { measurements.append("Live captions were interrupted during recording.") }
        var names: [String:String] = [:]
        var origins: [String:String] = [:]
        #if os(iOS) || BUDDY_VOICE_TESTS
        if !partial, source.status == .complete, messages.isEmpty {
            let confirmed = SpeechReview.flagged(rows, pending: reviews).filter { !$0.voiceUnclear && !$0.overlap }
            var introductions: [String:[String]] = [:]
            for row in confirmed where !row.uncertainWords {
                if let name = VoiceNames.introducedName(in: row.text) {
                    introductions[row.person, default: []].append(name)
                }
            }
            let matches = voices.matches(for: id, eligible: Set(confirmed.map(\.person)))
            let suggested = VoiceNames(introductions: introductions, matches: matches)
            names = suggested.names
            origins = suggested.origins
        }
        #endif
        product.present(id, rows: rows, duration: Double(source.durationMS) / 1_000,
                        partial: partial || source.status != .complete || !messages.isEmpty, gaps: messages,
                        configuration: source.configurationID, inputRevision: String(source.revision),
                        measurements: measurements, knownSpeakerIDs: source.speakerIDs.map(\.rawValue),
                        reviewItems: reviews, suggestedNames: names, nameOrigins: origins)
    }

    private static func recognitionSpans(_ gaps: [Gap], durationMS: Int) -> [Range<Int>]? {
        var spans: [Range<Int>] = []
        for gap in gaps where gap.reason == .recognitionFailed {
            guard let start = gap.startMS, let end = gap.endMS,
                  start >= (spans.last?.upperBound ?? 0), start < end, end <= durationMS else { return nil }
            spans.append(start..<end)
        }
        return spans
    }

    private static func hasSpeech(_ text: String) -> Bool {
        // Matches MeetingContract.Word.hasSpeech, which is package-internal.
        text.contains { $0.isLetter || $0.isNumber }
    }

    private static func measurement(_ stage: StageTiming) -> String? {
        guard stage.startMS >= 0, stage.endMS >= stage.startMS else { return nil }
        let label: String
        switch stage.stage {
        case "capture": label = "Capture"
        case "captureEnd": label = "Stop and drain"
        case "finalASR": label = "Final transcription"
        case "diarization": label = "Speaker separation"
        case "attribution": label = "Speaker assignment"
        case "voiceMatching": label = "Voice comparison"
        case "delivery": label = "Transcript handoff"
        default: return nil
        }
        // These are overlapping intervals from capture start, never a UI clock.
        return "\(label) · \(stage.startMS)–\(stage.endMS) ms from start"
    }

    private static func describe(_ gap: Gap) -> String {
        let reason: String
        switch gap.reason {
        case .interruption: reason = "Recording interrupted"
        case .inputLost: reason = "Microphone input lost"
        case .bufferLoss: reason = "Audio missing"
        case .recognitionFailed: reason = "Transcription interrupted"
        case .attributionFailed: reason = "Speakers not identified"
        }
        let start = gap.startMS.flatMap { $0 >= 0 ? $0 : nil }
        let end = gap.endMS.flatMap { $0 >= 0 ? $0 : nil }
        switch (start, end) {
        case let (a?, b?) where a <= b: return "\(reason) · \(a)–\(b) ms"
        case let (a?, nil): return "\(reason) · from \(a) ms, end unknown"
        case let (nil, b?): return "\(reason) · until \(b) ms, start unknown"
        default: return "\(reason) · time unknown"
        }
    }

    private static func problem(_ failure: SpeechFailure) -> String {
        switch failure {
        case .microphonePermissionRequired, .microphoneDenied: return "Allow microphone access in Settings to record."
        case .microphoneUnavailable, .captureFailed: return "The microphone stopped recording."
        case .missingAsset, .invalidAsset: return "A required speech model couldn’t load. Update Ledger without deleting the app."
        case .recognitionFailed: return "Final transcription failed."
        case .attributionFailed: return "Speaker identification failed."
        case .duplicateStart: return "A recording is already in progress."
        }
    }
}
