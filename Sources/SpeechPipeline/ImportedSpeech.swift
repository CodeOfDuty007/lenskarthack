import Foundation
import MeetingContract
import MeetingSession

/// A complete mono 16 kHz recording already has a valid end. Feed it to the
/// same drain/finalization path as a stopped microphone without manufacturing
/// a live preview, an input-loss gap, or any microphone permission checks.
public enum ImportedSpeech {
    public static func transcribe(
        _ request: SessionStart, samples: [Float],
        final: any FinalRecognizer, diarizer: any SpeakerDiarizer,
        mode: SpeakerCountMode = .automatic, trace: RunTrace? = nil
    ) async -> TerminalOutcome {
        guard !Task.isCancelled else { return .cancelled }
        guard !samples.isEmpty else { return .failed(.captureFailed, partial: nil) }
        let captions = DefaultCaptionStage()
        let pass = FinalPass(recognizer: final, diarizer: diarizer, captions: captions,
                             transcript: DefaultTranscriptStage(captions: captions, trace: trace),
                             mode: mode, nowMS: { Int(ProcessInfo.processInfo.systemUptime * 1_000) },
                             trace: trace)
        let session = SessionEngine(readiness: .ready, continuousPCM: true) { await pass.run($0) }
        let id = request.meetingID
        do {
            try await session.start(request)
            await session.beginDrain(id)
            guard await session.accept(CaptureBuffer(startSample: 0, samples: samples), meetingID: id) else {
                await session.cleanup(id)
                return .failed(.captureFailed, partial: nil)
            }
            await session.requestStop()
            // Cancellation of AsyncStream iteration leads directly to cleanup,
            // which signals the native worker and joins even a late return.
            var outcome: TerminalOutcome = .cancelled
            for await event in session.events {
                if case .terminal(let owner, let result) = event, owner == id {
                    outcome = result
                    break
                }
            }
            await session.cleanup(id)
            return Task.isCancelled ? .cancelled : outcome
        } catch {
            await session.cleanup(id)
            return Task.isCancelled ? .cancelled : .failed(error as? SpeechFailure ?? .captureFailed, partial: nil)
        }
    }
}
