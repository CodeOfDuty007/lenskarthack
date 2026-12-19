import MeetingContract
import MeetingSession

struct FinalPass: Sendable {
    let recognizer: any FinalRecognizer
    let diarizer: any SpeakerDiarizer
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
                gaps: gaps, configurationID: capture.request.configurationID, stageTimings: stages)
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
        let asrStart = elapsed()
        do {
            tokens = try await recognizer.recognize(samples: samples, startMS: 0)
        } catch {
            record("finalASR", from: asrStart)
            guard !Task.isCancelled else { return .cancelled }
            var usable = (error as? PartialRecognitionFailure)?.tokens ?? []
            // Only the last complete replacement is eligible for recovery.
            // Mark all salvaged text uncertain and never assign a voice.
            if usable.isEmpty, let snapshot = capture.lastPreview {
                usable = [snapshot.stableText, snapshot.draftText].filter { !$0.isEmpty }
                    .map { RecognizedToken(text: $0, timing: .unknown) }
            }
            guard !usable.isEmpty else { return .failed(.recognitionFailed, partial: nil) }
            return result(unresolved(usable, unclear: true), failure: .recognitionFailed)
        }
        record("finalASR", from: asrStart)
        guard !Task.isCancelled else { return .cancelled }
        guard !tokens.isEmpty else { return result(unresolved([])) }

        let segments: [DiarizationSegment]
        let diarizationStart = elapsed()
        do {
            segments = try await diarizer.diarize(samples: samples, mode: mode)
        } catch {
            record("diarization", from: diarizationStart)
            return result(unresolved(tokens), failure: .attributionFailed)
        }
        record("diarization", from: diarizationStart)
        guard !Task.isCancelled else { return .cancelled }

        let attributionStart = elapsed()
        do {
            let parts = try await transcript.assemble(meetingID: capture.request.meetingID,
                                                      tokens: tokens, segments: segments,
                                                      captureDurationMS: capture.durationMS)
            guard !parts.words.isEmpty, !parts.turns.isEmpty else { throw SpeechFailure.attributionFailed }
            record("attribution", from: attributionStart)
            return result(parts)
        } catch {
            record("attribution", from: attributionStart)
            return result(unresolved(tokens), failure: .attributionFailed)
        }
    }

    /// Preserve source boundaries and timing quality without joining different
    /// speakers together or claiming a segment timestamp is word precision.
    private func unresolved(_ tokens: [RecognizedToken], unclear: Bool = false) -> TranscriptParts {
        let words = tokens.enumerated().map { index, token in
            Word(id: "w\(index)", text: token.text, startMS: token.startMS,
                 endMS: token.endMS, timingQuality: token.timing)
        }
        let turns = words.map { word in
            Turn(id: "t-\(word.id)", startMS: word.startMS, endMS: word.endMS,
                 wordIDs: [word.id], text: word.text, status: .unresolved,
                 wordReviewReasons: unclear ? [.unclearWords] : [],
                 speakerReviewReasons: [.insufficientEvidence])
        }
        return TranscriptParts(words: words, turns: turns, speakerIDs: [])
    }
}
