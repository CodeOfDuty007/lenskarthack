import MeetingContract
import MeetingSession

struct FinalPass: Sendable {
    let recognizer: any FinalRecognizer
    let diarizer: any SpeakerDiarizer
    let captions: any CaptionStage
    let transcript: any TranscriptStage
    let mode: SpeakerCountMode
    let nowMS: @Sendable () -> Int
    let trace: RunTrace?

    func run(_ capture: CapturedAudio) async -> TerminalOutcome {
        var stages: [StageTiming] = []
        func elapsed() -> Int { max(capture.drainedMS, nowMS() - capture.originMS) }
        func record(_ name: String, from start: Int) {
            let end = max(start, elapsed())
            stages.append(StageTiming(stage: name, startMS: start, endMS: end))
            trace?.stage(name, start: capture.originMS + start, end: capture.originMS + end)
        }
        func result(_ parts: TranscriptParts, failure: GapReason? = nil) -> TerminalOutcome {
            let gaps = failure.map { [Gap(reason: $0)] } ?? []
            let original = OriginalTranscript(meetingID: capture.request.meetingID,
                status: failure == nil ? .complete : .partial, durationMS: capture.durationMS,
                words: parts.words, turns: parts.turns, speakerIDs: parts.speakerIDs,
                gaps: gaps, configurationID: capture.request.configurationID, stageTimings: stages,
                reviewItems: parts.reviewItems)
            return gaps.isEmpty ? .complete(original) : .partial(original, gaps: gaps)
        }

        // Preserve the time axis through discontinuities. Silence stands only
        // for missing indices, never for spare capacity in a tap buffer.
        var samples: [Float] = []
        for buffer in capture.buffers {
            guard !Task.isCancelled else { return .cancelled }
            let missing = buffer.startSample - samples.count
            if missing > 0 { samples.append(contentsOf: repeatElement(0, count: missing)) }
            samples.append(contentsOf: buffer.samples)
        }

        let tokens: [RecognizedToken]
        let recognitionFailed: Bool
        let asrStart = elapsed()
        do {
            tokens = try await recognizer.recognize(samples: samples, startMS: 0)
            recognitionFailed = false
        } catch {
            tokens = (error as? PartialRecognitionFailure)?.tokens ?? []
            recognitionFailed = true
        }
        record("finalASR", from: asrStart)
        guard !Task.isCancelled else { return .cancelled }
        let id = capture.request.meetingID
        var drafts = await (captions as? DefaultCaptionStage)?.drafts(for: id) ?? []
        if drafts.isEmpty, let snapshot = capture.lastPreview {
            let reading = snapshot.stableText + snapshot.draftText
            if Word.hasSpeech(reading) { drafts = [RecognizedToken(text: reading, timing: .unknown)] }
        }
        let reviewed = ReviewedText(tokens: tokens, drafts: drafts, duration: capture.durationMS, trace: trace)
        guard !Task.isCancelled else { return .cancelled }
        guard reviewed.hasWords else {
            if reviewed.hadPreview {
                return result(reviewed.noWords(preview: capture.lastPreview), failure: .recognitionFailed)
            }
            if recognitionFailed { return .failed(.recognitionFailed, partial: nil) }
            return result(reviewed.noWords())
        }
        if recognitionFailed { return result(reviewed.unresolved(unclear: true), failure: .recognitionFailed) }

        let segments: [DiarizationSegment]
        let diarizationStart = elapsed()
        do {
            segments = try await diarizer.diarize(samples: samples, mode: mode)
        } catch {
            record("diarization", from: diarizationStart)
            return result(reviewed.unresolved(), failure: .attributionFailed)
        }
        record("diarization", from: diarizationStart)
        guard !Task.isCancelled else { return .cancelled }

        let attributionStart = elapsed()
        do {
            let parts: TranscriptParts
            if let stage = transcript as? DefaultTranscriptStage {
                parts = stage.assemble(reviewed, segments: segments)
            } else {
                let assembled = try await transcript.assemble(meetingID: id, tokens: tokens, segments: segments,
                                                              captureDurationMS: capture.durationMS)
                parts = try reviewed.applyingReview(to: assembled)
            }
            guard OriginalTranscript.validLinks(words: parts.words, turns: parts.turns,
                    speakers: parts.speakerIDs, items: parts.reviewItems) else {
                throw SpeechFailure.attributionFailed
            }
            record("attribution", from: attributionStart)
            return result(parts)
        } catch {
            record("attribution", from: attributionStart)
            return result(reviewed.unresolved(), failure: .attributionFailed)
        }
    }
}
