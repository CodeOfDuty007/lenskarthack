import Foundation
import MeetingContract
import SpeechText
import SpeakerAttribution

/// One builder per session. Bind on the first callback because the caller
/// supplies the meeting ID at start, after the session has been constructed.
public actor DefaultCaptionStage: CaptionStage {
    private var owner: MeetingID?
    private var builder: LiveCaptionBuilder?
    private var frozen = false

    public init() {}

    public func snapshot(meetingID: MeetingID, sequence: Int, window: Range<Int>,
                         micLevel: Double, tokens: [RecognizedToken]) -> LiveSnapshot? {
        guard !frozen, !Task.isCancelled else { return nil }
        if owner == nil {
            owner = meetingID
            builder = LiveCaptionBuilder(meetingID: meetingID)
        }
        guard owner == meetingID else { return nil }
        return builder?.ingest(sequence: sequence, windowStartMS: window.lowerBound,
                               windowEndMS: window.upperBound, tokens: tokens,
                               elapsedMS: window.upperBound, micLevel: micLevel)
    }

    public func freeze() async {
        frozen = true
        builder?.freeze()
    }

    func drafts(for meetingID: MeetingID) -> [RecognizedToken] {
        guard owner == meetingID else { return [] }
        return builder?.draftTokens ?? []
    }
}

public struct DefaultTranscriptStage: TranscriptStage {
    private let captions: DefaultCaptionStage

    private let trace: RunTrace?
    let attributor = TranscriptAttributor()

    public init(captions: DefaultCaptionStage, trace: RunTrace? = nil) {
        self.captions = captions
        self.trace = trace
    }

    public func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                         segments: [DiarizationSegment]) async throws -> TranscriptParts {
        // Without a capture duration, leave retry windows unavailable.
        try await assemble(meetingID: meetingID, tokens: tokens, segments: segments, captureDurationMS: 0)
    }

    public func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                         segments: [DiarizationSegment], captureDurationMS: Int) async throws -> TranscriptParts {
        let drafts = await captions.drafts(for: meetingID)
        try Task.checkCancellation()
        let reviewed = ReviewedText(tokens: tokens, drafts: drafts, duration: captureDurationMS, trace: trace)
        try Task.checkCancellation()
        return assemble(reviewed, segments: segments)
    }

    func assemble(_ reviewed: ReviewedText, segments: [DiarizationSegment]) -> TranscriptParts {
        guard reviewed.hasWords else { return reviewed.noWords() }
        let text = reviewed.text
        let labels = attributor.attribute(words: text.words, segments: segments,
                                          disputedWordIDs: text.disputedWordIDs)
        return TranscriptParts(words: text.words, turns: labels.turns, speakerIDs: labels.speakerIDs,
                               reviewItems: reviewed.reviews(near: labels.turns))
    }
}

public extension LocalSpeechSession {
    static func make(capture: any AudioCaptureSource, assets: any ModelAssetCatalog,
                     live: any LiveRecognizer, final: any FinalRecognizer, diarizer: any SpeakerDiarizer,
                     trace: RunTrace? = nil, mode: SpeakerCountMode = .automatic,
                     windowMS: Int = 8_000, stepMS: Int = 1_000,
                     nowMS: @escaping @Sendable () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1_000) })
        -> LocalSpeechSession {
        let captions = DefaultCaptionStage()
        return LocalSpeechSession(capture: capture, assets: assets, live: live, final: final,
                                  diarizer: diarizer, captions: captions,
                                  transcript: DefaultTranscriptStage(captions: captions, trace: trace), trace: trace,
                                  mode: mode, windowMS: windowMS, stepMS: stepMS, nowMS: nowMS)
    }
}
