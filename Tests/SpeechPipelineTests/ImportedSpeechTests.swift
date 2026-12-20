import Foundation
import MeetingContract
import SpeechPipeline
import Testing

private actor FileSpeechProbe: FinalRecognizer, SpeakerDiarizer {
    let (entered, signal) = AsyncStream<Void>.makeStream()
    private(set) var finalFrames = 0
    private(set) var diarizedFrames = 0
    private(set) var mode: SpeakerCountMode?
    private(set) var interrupted = false
    let block: Bool

    init(block: Bool = false) { self.block = block }

    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        #expect(startMS == 0)
        finalFrames = samples.count
        signal.yield(())
        if block {
            do { try await Task.sleep(for: .seconds(10)) }
            catch { interrupted = Task.isCancelled; throw error }
        }
        return [
            .init(text: "कल", startMS: 240, endMS: 540, timing: .word),
            .init(text: "Friday", startMS: 600, endMS: 900, timing: .word)
        ]
    }

    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        self.mode = mode
        diarizedFrames = samples.count
        return [.init(localSpeaker: "one", startMS: 0, endMS: 1_000)]
    }
}

private func fileRequest() -> SessionStart {
    .init(meetingID: MeetingID(), localStart: Date(), timeZoneID: "Asia/Kolkata", configurationID: "import-test")
}

@Test func importedSpeechUsesCompleteAudioAndNoMicrophone() async {
    let speech = FileSpeechProbe()
    let request = fileRequest()
    let frames = [Float](repeating: 0.1, count: 16_015)
    let result = await ImportedSpeech.transcribe(request, samples: frames, final: speech,
                                                 diarizer: speech, mode: .knownDiagnostic(2))
    guard case .complete(let source) = result else {
        Issue.record("Expected a complete import, received \(result)")
        return
    }
    #expect(source.configurationID == request.configurationID)
    #expect(source.meetingID == request.meetingID)
    #expect(source.durationMS == 1_000)
    #expect(source.gaps.isEmpty)
    #expect(source.words.map(\.text) == ["कल", "Friday"])
    #expect(source.words.first?.startMS == 240)
    #expect(source.words.last?.endMS == 900)
    #expect(source.turns.first?.speakerID != nil)
    #expect(await speech.finalFrames == frames.count)
    #expect(await speech.diarizedFrames == frames.count)
    #expect(await speech.mode == .knownDiagnostic(2))
}

@Test func cancelledImportStopsAndJoinsTheRecognizer() async {
    let speech = FileSpeechProbe(block: true)
    let task = Task {
        await ImportedSpeech.transcribe(fileRequest(), samples: [0.1], final: speech, diarizer: speech)
    }
    var entry = speech.entered.makeAsyncIterator()
    _ = await entry.next()
    task.cancel()
    #expect(await task.value == .cancelled)
    #expect(await speech.interrupted)
    #expect(await speech.diarizedFrames == 0)
}

@Test func emptyImportNeverStartsRecognition() async {
    let speech = FileSpeechProbe()
    let result = await ImportedSpeech.transcribe(fileRequest(), samples: [], final: speech, diarizer: speech)
    #expect(result == .failed(.captureFailed, partial: nil))
    #expect(await speech.finalFrames == 0)
}

@Test func importPreservesDeferredModelFailures() async {
    for problem in [SpeechFailure.missingAsset(.finalRecognition), .invalidAsset(.finalRecognition)] {
        let decoder = SessionInference(preview: nil, final: { throw problem }, speaker: { FileSpeechProbe() })
        let result = await ImportedSpeech.transcribe(fileRequest(), samples: [0.1], final: decoder, diarizer: decoder)
        #expect(result == .failed(problem, partial: nil))
    }
}
