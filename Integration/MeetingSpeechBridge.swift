// COMPILE-UNVERIFIED — iPhone app target only, alongside MeetingProduct/src.
import AVFoundation
import Combine
import Foundation
import MeetingContract
import SpeechEnginesIOS
import SpeechPipeline

@MainActor
final class MeetingSpeechBridge: ObservableObject {
    let product: MeetingProduct
    private let configurationID: String
    private let assets: LocalModelAssets
    private var session: LocalSpeechSession?
    private var preparing = false
    private var activeID: UUID?
    private var consumer: Task<Void, Never>?

    init(configurationID: String,
         modelDirectory: URL = Bundle.main.bundleURL.appendingPathComponent("SpeechModels", isDirectory: true),
         product: MeetingProduct? = nil) {
        self.configurationID = configurationID
        self.product = product ?? MeetingProduct()
        assets = LocalModelAssets(files: [
            .liveRecognition: modelDirectory.appendingPathComponent("live.bin"),
            .finalRecognition: modelDirectory.appendingPathComponent("final.bin"),
            .segmentation: modelDirectory.appendingPathComponent("segmentation.onnx"),
            .embedding: modelDirectory.appendingPathComponent("embedding.onnx")
        ])
        self.product.connect(
            availability: "Checking local speech models…",
            start: { [weak self] (id: UUID) in self?.start(id) },
            stop: { [weak self] id in self?.stop(id) },
            retry: nil, // No retained recording to reanalyse. B owns notes retry.
            clear: { [weak self] id in self?.clear(id) }
        )
    }

    deinit { consumer?.cancel() }

    /// Call on first appearance and when returning from Settings.
    func prepare() async {
        guard !preparing, consumer == nil else { return }
        preparing = true
        defer { preparing = false }
        product.setAvailability("Checking local speech models…")
        guard !configurationID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            product.setAvailability("The speech configuration ID is missing.")
            return
        }
        do {
            if case .unavailable(let reason) = await assets.readiness() { throw reason }
            if AVAudioApplication.shared.recordPermission == .undetermined {
                product.setAvailability(SpeechFailure.microphonePermissionRequired.message)
                _ = await AVAudioApplication.requestRecordPermission()
            }
            if AVAudioApplication.shared.recordPermission == .denied { throw SpeechFailure.microphoneDenied }
            if session == nil {
                product.setAvailability("Opening local speech models…")
                session = try await Task.detached(priority: .userInitiated) { [assets] in
                    LocalSpeechSession.make(
                        capture: MicrophoneCaptureSource(), assets: assets,
                        live: try WhisperLiveRecognizer(assets: assets),
                        final: try WhisperFinalRecognizer(assets: assets),
                        diarizer: try SherpaSpeakerDiarizer(assets: assets), mode: .automatic
                    )
                }.value
            }
            guard let session else { throw SpeechFailure.captureFailed }
            if case .unavailable(let reason) = await session.readiness() { throw reason }
            product.setAvailability(nil)
        } catch {
            session = nil
            product.setAvailability((error as? SpeechFailure)?.message ?? "Couldn’t open the local speech models.")
        }
    }

    private func start(_ id: UUID) {
        guard product.meetingID == id, consumer == nil, let session else { return }
        activeID = id
        let request = SessionStart(meetingID: MeetingID(rawValue: id.uuidString), localStart: Date(),
                                   timeZoneID: TimeZone.current.identifier, configurationID: configurationID)
        consumer = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await session.start(request)
                // A silent or slow first window must still leave Stop reachable
                // after the microphone has acknowledged startup.
                let fallback = Task { [weak self] in
                    try await Task.sleep(for: .milliseconds(1500))
                    self?.beginIfNeeded(id)
                }
                defer { fallback.cancel() }
                var finished = false
                for await event in session.events {
                    guard !Task.isCancelled, let self, self.isCurrent(id) else { break }
                    guard event.meetingID == request.meetingID else { continue }
                    if self.receive(event, id: id) {
                        finished = true
                        break
                    }
                }
                if !finished && !Task.isCancelled { throw SpeechFailure.captureFailed }
            } catch {
                if self?.isCurrent(id) == true {
                    let failure = error as? SpeechFailure ?? .captureFailed
                    self?.product.fail(id, reason: failure.message)
                }
            }
            // Also runs when B clears synchronously from cancelled() or when
            // the app root releases the bridge during startup.
            await session.cleanup(request.meetingID)
            if self?.activeID == id { self?.session = nil }
        }
    }

    private func isCurrent(_ id: UUID) -> Bool {
        activeID == id && product.meetingID == id
    }

    private func stop(_ id: UUID) {
        guard isCurrent(id), let session else { return }
        Task { await session.requestStop() }
    }

    private func clear(_ id: UUID) {
        guard activeID == id, let consumer else { return }
        activeID = nil
        session = nil
        product.setAvailability("Releasing the microphone…")
        consumer.cancel()
        Task { [weak self] in
            await consumer.value // Includes cleanup even if clear raced with start.
            self?.consumer = nil
            await self?.prepare()
        }
    }

    private func beginIfNeeded(_ id: UUID) {
        if isCurrent(id), product.phase == .asking { product.recordingBegan(id) }
    }

    /// Return true only for the first terminal belonging to this meeting.
    private func receive(_ event: SpeechEvent, id: UUID) -> Bool {
        switch event {
        case .snapshot(let snapshot):
            beginIfNeeded(id)
            product.display(id, sequence: snapshot.sequence, seconds: seconds(snapshot.elapsedMS),
                            level: Float(snapshot.micLevel), caption: snapshot.stableText + snapshot.draftText)
        case .progress(_, let stage):
            beginIfNeeded(id)
            if stage == "liveRecognitionFailed" {
                // This progress event occurs during capture. processing() hides Stop.
                if product.phase == .recording {
                    product.setAvailability("Live captions are unavailable. Recording continues.")
                }
            } else {
                product.processing(id, message: "Finishing the transcript…")
            }
        case .terminal(let meetingID, let outcome):
            switch outcome {
            case .cancelled:
                product.cancelled(id)
            case .failed(let reason, nil):
                product.fail(id, reason: reason.message)
            case .complete(let transcript):
                guard transcript.meetingID == meetingID else { return false }
                present(transcript, id: id)
            case .partial(let transcript, let gaps):
                guard transcript.meetingID == meetingID else { return false }
                present(transcript, id: id, partial: true, gaps: gaps)
            case .failed(let reason, let transcript?):
                guard transcript.meetingID == meetingID else { return false }
                present(transcript, id: id, partial: true, failure: reason)
            }
            return true
        }
        return false
    }

    private func present(_ transcript: OriginalTranscript, id: UUID, partial: Bool = false,
                         gaps: [Gap] = [], failure: SpeechFailure? = nil) {
        guard transcript.status != .empty, transcript.turns.contains(where: {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) else {
            product.fail(id, reason: failure?.message ?? "No clear speech was found. Move closer and try again.")
            return
        }
        // An automatic stop can precede the first preview.
        beginIfNeeded(id)
        if product.phase == .recording { product.processing(id, message: "Finishing the transcript…") }
        var missing = transcript.gaps
        for gap in gaps where !missing.contains(gap) { missing.append(gap) }
        var messages = missing.map(\.message)
        if let failure { messages.append(failure.message) }
        // Contract v1.2: unanchored draft-vs-final warnings (e.g. a quiet reply the
        // final decode dropped). Mark the nearest rows for review and keep the
        // warning text. Never add turns or assign a speaker.
        let flagged = Set(transcript.reviewItems.flatMap(\.nearestTurnIDs))
        for item in transcript.reviewItems {
            messages.append("Check \(item.category.rawValue): live caption heard \"\(item.draftReading)\", final transcript has \"\(item.finalReading)\"")
        }
        product.present(id, rows: transcript.turns.map { ReviewLine(turn: $0, flagged: flagged.contains($0.id)) },
                        duration: seconds(transcript.durationMS),
                        partial: partial || transcript.status == .partial || !messages.isEmpty,
                        gaps: messages, configuration: transcript.configurationID,
                        inputRevision: String(transcript.revision),
                        knownSpeakerIDs: transcript.speakerIDs.map(\.rawValue))
    }
}

private func seconds(_ milliseconds: Int) -> Double { Double(milliseconds) / 1_000 }

private extension ReviewLine {
    init(turn: Turn, flagged: Bool = false) {
        var reasons = turn.speakerReviewReasons + turn.wordReviewReasons
        if flagged && !reasons.contains(.draftFinalDisagreement) { reasons.append(.draftFinalDisagreement) }
        self.init(id: turn.id, start: turn.startMS.map(seconds), end: turn.endMS.map(seconds),
                  text: turn.text, person: turn.status == .resolved ? turn.speakerID?.rawValue : nil,
                  overlap: turn.overlap || turn.status == .overlap || reasons.contains(.overlap),
                  uncertainWords: flagged || !turn.wordReviewReasons.isEmpty,
                  reviewReason: reasons.isEmpty ? nil : reasons.map(\.message).joined(separator: " · "),
                  wordIDs: turn.wordIDs)
    }
}

private extension ReviewReason {
    var message: String {
        switch self {
        case .lowCoverage: "Limited speaker coverage"
        case .narrowLead: "Similar speaker scores"
        case .overlap: "Overlapping voices"
        case .tooShortForVoiceCheck: "Too short to verify the voice"
        case .invalidTiming: "Unreliable timing"
        case .draftFinalDisagreement: "Draft and final wording differ"
        case .unclearWords: "Check wording"
        case .insufficientEvidence: "Insufficient speaker evidence"
        case .ambiguousMapping: "Speaker match uncertain"
        }
    }
}

private extension Gap {
    var message: String {
        let detail = switch reason {
        case .interruption: "Recording interrupted"
        case .inputLost: "Microphone input lost"
        case .bufferLoss: "Audio missing"
        case .recognitionFailed: "Transcription incomplete"
        case .attributionFailed: "Speaker identification incomplete"
        }
        switch (startMS, endMS) {
        case let (start?, end?): return "\(detail) (\(seconds(start))–\(seconds(end)) s)"
        case let (start?, nil): return "\(detail) from \(seconds(start)) s"
        case let (nil, end?): return "\(detail) until \(seconds(end)) s"
        case (nil, nil): return "\(detail) (time unknown)"
        }
    }
}

private extension SpeechFailure {
    var message: String {
        switch self {
        case .microphonePermissionRequired: "Allow microphone access to record."
        case .microphoneDenied: "Enable microphone access for this app in Settings."
        case .microphoneUnavailable: "The built-in microphone is unavailable. Check the audio route."
        case .missingAsset(let asset): "Missing local \(asset.modelName) model."
        case .invalidAsset(let asset): "The local \(asset.modelName) model could not be read."
        case .captureFailed: "The microphone recording failed."
        case .recognitionFailed: "On-device transcription failed."
        case .attributionFailed: "On-device speaker identification failed."
        case .duplicateStart: "This speech session has already started."
        }
    }
}

private extension SpeechAsset {
    var modelName: String {
        switch self {
        case .liveRecognition: "live caption"
        case .finalRecognition: "final transcript"
        case .segmentation: "speaker segmentation"
        case .embedding: "speaker embedding"
        }
    }
}
