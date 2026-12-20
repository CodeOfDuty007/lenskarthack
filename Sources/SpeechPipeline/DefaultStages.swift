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
    private var decodedWindows: [Range<Int>] = []

    public init() {}

    public func snapshot(meetingID: MeetingID, sequence: Int, window: Range<Int>,
                         micLevel: Double, tokens: [RecognizedToken]) -> LiveSnapshot? {
        guard !frozen, !Task.isCancelled else { return nil }
        if owner == nil {
            owner = meetingID
            builder = LiveCaptionBuilder(meetingID: meetingID)
        }
        guard owner == meetingID else { return nil }
        guard let result = builder?.ingest(sequence: sequence, windowStartMS: window.lowerBound,
                                           windowEndMS: window.upperBound, tokens: tokens,
                                           elapsedMS: window.upperBound, micLevel: micLevel) else { return nil }
        // Accepted windows have nondecreasing starts. Compact overlaps as
        // they arrive. Hidden intervals never reach this method.
        if let last = decodedWindows.last, window.lowerBound <= last.upperBound {
            decodedWindows[decodedWindows.count - 1] = last.lowerBound..<max(last.upperBound,window.upperBound)
        } else {
            decodedWindows.append(window)
        }
        return result
    }

    public func freeze() async {
        frozen = true
        builder?.freeze()
    }

    func preview(for meetingID: MeetingID) -> (tokens: [RecognizedToken], windows: [Range<Int>]) {
        guard owner == meetingID else { return ([], []) }
        return (builder?.draftTokens ?? [], decodedWindows)
    }
}

public struct DefaultTranscriptStage: TranscriptStage {
    private let captions: DefaultCaptionStage

    private let trace: RunTrace?
    let simple = SimpleAttributor()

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
        let preview = await captions.preview(for: meetingID)
        try Task.checkCancellation()
        let reviewed = try ReviewedText(tokens: tokens, drafts: preview.tokens, duration: captureDurationMS,
                                        trace: trace, windows: preview.windows, checkCancellation: Task.checkCancellation)
        try Task.checkCancellation()
        return assemble(reviewed, segments: segments)
    }

    func assemble(_ reviewed: ReviewedText, segments: [DiarizationSegment]) -> TranscriptParts {
        guard reviewed.hasWords else { return reviewed.noWords() }
        let text = reviewed.text
        let disputed = reviewed.materialWordIDs
        let result = simple.attribute(words: text.words, segments: segments, disputedWordIDs: disputed)
        let turns = Self.isolateDisputes(result.turns, words:text.words, disputed:disputed)
        return TranscriptParts(words: text.words, turns: reviewed.withWordingReview(turns), speakerIDs: result.speakerIDs,
                               reviewItems: reviewed.reviews(near: turns))
    }

    /// One changed word shouldn't invalidate every sentence of a speaker's
    /// turn. Keep the speaker, exact source tokens and measured word times.
    static func isolateDisputes(_ turns: [Turn], words: [Word], disputed: Set<WordID>) -> [Turn] {
        guard !disputed.isEmpty else { return turns }
        let table = Dictionary(uniqueKeysWithValues:words.map { ($0.id,$0) })
        return turns.flatMap { turn -> [Turn] in
            guard turn.status == .resolved, !turn.overlap,
                  turn.wordReviewReasons == [.draftFinalDisagreement] else { return [turn] }
            let parts = turn.wordIDs.compactMap { table[$0] }
            guard parts.count == turn.wordIDs.count, parts.allSatisfy({ $0.timingQuality == .word }) else { return [turn] }
            var groups = [[Word]](), current = [Word]()
            for part in parts {
                current.append(part)
                if let last = part.text.last, ".!?।".contains(last), current.count >= 3 {
                    groups.append(current)
                    current = []
                }
            }
            if !current.isEmpty { groups.append(current) }
            guard groups.count > 1, groups.contains(where: { disputed.isDisjoint(with:$0.map(\.id)) })
            else { return [turn] }
            let pieces = groups.map { group -> Turn in
                let ids = group.map(\.id)
                let line = group.reduce(into:"") { s, word in
                    if !s.isEmpty && !word.text.allSatisfy(\.isPunctuation) { s += " " }
                    s += word.text
                }
                return Turn(id:"turn-\(ids[0])",startMS:group.first?.startMS,endMS:group.last?.endMS,
                    wordIDs:ids,text:line,speakerID:turn.speakerID,status:turn.status,
                    wordReviewReasons:disputed.isDisjoint(with:ids) ? [] : [.draftFinalDisagreement],
                    speakerReviewReasons:turn.speakerReviewReasons)
            }
            return pieces.map(\.text).joined(separator:" ") == turn.text ? pieces : [turn]
        }
    }
}

public extension LocalSpeechSession {
    static func make(capture: any AudioCaptureSource, assets: any ModelAssetCatalog,
                     live: any LiveRecognizer, final: any FinalRecognizer, diarizer: any SpeakerDiarizer,
                     trace: RunTrace? = nil, mode: SpeakerCountMode = .automatic,
                     windowMS: Int = 8_000, stepMS: Int = 1_000,
                     liveStepMS: (@Sendable () -> Int)? = nil,
                     nowMS: @escaping @Sendable () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1_000) })
        -> LocalSpeechSession {
        let captions = DefaultCaptionStage()
        return LocalSpeechSession(capture: capture, assets: assets, live: live, final: final,
                                  diarizer: diarizer, captions: captions,
                                  transcript: DefaultTranscriptStage(captions: captions, trace: trace), trace: trace,
                                  mode: mode, windowMS: windowMS, stepMS: stepMS,
                                  liveStepMS: liveStepMS, nowMS: nowMS)
    }
}
