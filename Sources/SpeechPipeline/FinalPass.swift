import MeetingContract
import MeetingSession

/// An optional local analysis of resolved turns. Implementations must release
/// the PCM before returning and never attach model vectors to a transcript.
/// A failed comparison must not invalidate the transcription or its evidence.
public protocol VoiceAnalyzingDiarizer: SpeakerDiarizer {
    func analyzeVoices(meetingID: MeetingID, samples: [Float],
                       turns: [Turn], segments: [DiarizationSegment]) async
}

/// An empty list means the decoder could not reliably localize the loss.
/// Never clamp, reorder or discard a bad range to make other words look safe.
private struct RecognitionLoss {
    let missing: [Range<Int>]
    let durationMS: Int

    init(_ ranges: [Range<Int>], durationMS: Int) {
        self.durationMS = durationMS
        var end = 0
        for range in ranges {
            guard range.lowerBound >= end, range.lowerBound < range.upperBound,
                  range.upperBound <= durationMS else {
                missing = []
                return
            }
            end = range.upperBound
        }
        missing = ranges
    }

    var gaps: [Gap] {
        guard !missing.isEmpty else { return [Gap(reason: .recognitionFailed)] }
        return missing.map { Gap(startMS: $0.lowerBound, endMS: $0.upperBound, reason: .recognitionFailed) }
    }

    func affects(_ startMS: Int?, _ endMS: Int?) -> Bool {
        guard !missing.isEmpty, let startMS, let endMS, startMS >= 0, startMS < endMS,
              endMS <= durationMS else { return true }
        return missing.contains { $0.overlaps(startMS..<endMS) }
    }

    func reviewed(_ turn: Turn) -> Turn {
        guard affects(turn.startMS, turn.endMS) else { return turn }
        var reasons = turn.wordReviewReasons
        if !reasons.contains(.unclearWords) { reasons.append(.unclearWords) }
        return Turn(id: turn.id, startMS: turn.startMS, endMS: turn.endMS,
                    wordIDs: turn.wordIDs, text: turn.text, status: turn.overlap ? .overlap : .unresolved,
                    overlap: turn.overlap, wordReviewReasons: reasons, speakerReviewReasons: turn.speakerReviewReasons)
    }
}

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
        // Both entry points drain to one buffer on the original time axis.
        // The ledger has already released the individual microphone taps.
        guard !Task.isCancelled else { return .cancelled }
        guard capture.buffers.count == 1, let buffer = capture.buffers.first, buffer.startSample == 0
        else { return .failed(.captureFailed, partial:nil) }
        let samples = buffer.samples

        let tokens: [RecognizedToken]
        let loss: RecognitionLoss?
        var recognitionFailure: SpeechFailure = .recognitionFailed
        let asrStart = elapsed()
        do {
            tokens = try await recognizer.recognize(samples: samples, startMS: 0)
            loss = nil
        } catch is CancellationError {
            return .cancelled
        } catch {
            // Distinguish an unusable bundled model from an ordinary decode failure.
            // A surviving draft still follows the private unconfirmed-speech path below.
            if let problem = error as? SpeechFailure,
               problem == .missingAsset(.finalRecognition) || problem == .invalidAsset(.finalRecognition) {
                recognitionFailure = problem
            }
            let partial = error as? PartialRecognitionFailure
            tokens = partial?.tokens ?? []
            loss = RecognitionLoss(partial?.missingMS ?? [], durationMS: capture.durationMS)
        }
        record("finalASR", from: asrStart)
        guard !Task.isCancelled else { return .cancelled }
        func result(_ parts: TranscriptParts, failure: GapReason? = nil) -> TerminalOutcome {
            guard !Task.isCancelled else { return .cancelled }
            var gaps = loss?.gaps ?? []
            if let failure, !gaps.contains(Gap(reason: failure)) { gaps.append(Gap(reason: failure)) }
            let turns = loss.map { parts.turns.map($0.reviewed) } ?? parts.turns
            let original = OriginalTranscript(meetingID: capture.request.meetingID,
                status: gaps.isEmpty ? .complete : .partial, durationMS: capture.durationMS,
                words: parts.words, turns: turns, speakerIDs: parts.speakerIDs,
                gaps: gaps, configurationID: capture.request.configurationID, stageTimings: stages,
                reviewItems: parts.reviewItems)
            if gaps.isEmpty { return .complete(original) }
            if parts.words.isEmpty { return .failed(.recognitionFailed, partial: original) }
            return .partial(original, gaps: gaps)
        }
        let id = capture.request.meetingID
        let preview = await (captions as? DefaultCaptionStage)?.preview(for: id)
        var drafts = preview?.tokens ?? []
        if drafts.isEmpty, let snapshot = capture.lastPreview {
            let reading = snapshot.stableText + snapshot.draftText
            if Word.hasSpeech(reading) { drafts = [RecognizedToken(text: reading, timing: .unknown)] }
        }
        let reviewed: ReviewedText
        do {
            reviewed = try ReviewedText(tokens: tokens, drafts: drafts, duration: capture.durationMS,
                                        trace: trace, windows: preview?.windows ?? [],
                                        checkCancellation: Task.checkCancellation)
        } catch {
            return .cancelled
        }
        guard !Task.isCancelled else { return .cancelled }
        guard reviewed.hasWords else {
            if reviewed.hadPreview {
                // A known failed span cannot establish where all the live
                // speech went. Keep the unconfirmed reading private.
                return result(reviewed.noWords(preview: capture.lastPreview), failure: .recognitionFailed)
            }
            if loss?.missing.isEmpty == true { return .failed(recognitionFailure, partial: nil) }
            return result(reviewed.noWords())
        }
        // Diarize the entire original recording only if a retained word can
        // use a speaker label. Keep untimed or affected speech for review.
        if let loss, !reviewed.text.words.contains(where: {
            Word.hasSpeech($0.text) && !loss.affects($0.startMS, $0.endMS)
        }) {
            return result(reviewed.unresolved(unclear: true))
        }

        // Live captions and damaged decodes stay out of the early reader.
        // The only authoritative result still comes from the terminal event.
        if loss == nil, capture.gaps.isEmpty {
            (recognizer as? SessionInference)?.offerReading(id, words: reviewed.text.words)
        }
        guard !Task.isCancelled else { return .cancelled }
        let segments: [DiarizationSegment]
        let diarizationStart = elapsed()
        do {
            segments = try await diarizer.diarize(samples: samples, mode: mode)
        } catch is CancellationError {
            return .cancelled
        } catch {
            record("diarization", from: diarizationStart)
            guard !Task.isCancelled else { return .cancelled }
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
            if loss == nil, capture.gaps.isEmpty, capture.sampleRate == 16_000,
               let analyzer = diarizer as? any VoiceAnalyzingDiarizer {
                guard !Task.isCancelled else { return .cancelled }
                let start = elapsed()
                await analyzer.analyzeVoices(meetingID: id, samples: samples,
                                             turns: parts.turns, segments: segments)
                guard !Task.isCancelled else { return .cancelled }
                record("voiceMatching", from: start)
            }
            return result(parts)
        } catch is CancellationError {
            return .cancelled
        } catch {
            record("attribution", from: attributionStart)
            return result(reviewed.unresolved(), failure: .attributionFailed)
        }
    }
}
