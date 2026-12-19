import Foundation
import MeetingContract

/// Indices count mono Float32 frames at 16 kHz, including time lost to gaps.
/// Use the next original index after a gap. Never renumber subsequent audio.
public enum CaptureEvent: Sendable {
    case samples(startSample: Int, samples: [Float])
    case gap(Gap)
}

/// One ordered, lossless stream per start. Stop flushes conversion and finishes
/// the stream. On a fatal capture fault yield a gap, release and finish early.
/// A throwing start must release any partially acquired resources.
public protocol AudioCaptureSource: Sendable {
    func readiness() async -> SpeechReadiness
    func start() async throws -> AsyncStream<CaptureEvent>
    func stop() async
}

/// Return absolute capture offsets, adding the supplied origin exactly once.
/// Release sample storage before returning, including on cancellation.
/// Never dispatch unjoined work that retains meeting audio.
public protocol LiveRecognizer: Sendable {
    func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken]
}

/// Apply the same sample-lifetime rule as LiveRecognizer.
public protocol FinalRecognizer: Sendable {
    func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken]
}

/// Salvaged words and any known losses on the original capture timeline.
/// Supply ordered, non-overlapping half-open millisecond ranges. Leave the
/// list empty when the failed audio cannot be located reliably.
public struct PartialRecognitionFailure: Error, Sendable {
    public let tokens: [RecognizedToken]
    public let missingMS: [Range<Int>]

    public init(tokens: [RecognizedToken], missingMS: [Range<Int>] = []) {
        self.tokens = tokens
        self.missingMS = missingMS
    }
}

/// Apply the same sample-lifetime rule as LiveRecognizer.
public protocol SpeakerDiarizer: Sendable {
    func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment]
}

/// Allocate per meeting. Return a full replacement or nil for no update.
public protocol CaptionStage: Sendable {
    func snapshot(meetingID: MeetingID, sequence: Int, window: Range<Int>,
                  micLevel: Double, tokens: [RecognizedToken]) async -> LiveSnapshot?
    func freeze() async
}

public extension CaptionStage {
    /// Stateless caption stages need no stop hook.
    func freeze() async {}
}

/// Turn carries separate word and speaker review reasons.
public struct TranscriptParts: Sendable {
    public let words: [Word]
    public let turns: [Turn]
    public let speakerIDs: [SpeakerID]
    public let reviewItems: [TranscriptReviewItem]

    public init(words: [Word], turns: [Turn], speakerIDs: [SpeakerID],
                reviewItems: [TranscriptReviewItem] = []) {
        self.words = Word.ordered(words)
        self.turns = Turn.covering(self.words, with: turns)
        self.speakerIDs = speakerIDs
        self.reviewItems = reviewItems
    }
}

public protocol TranscriptStage: Sendable {
    func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                  segments: [DiarizationSegment]) async throws -> TranscriptParts
    func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                  segments: [DiarizationSegment], captureDurationMS: Int) async throws -> TranscriptParts
}

public extension TranscriptStage {
    func assemble(meetingID: MeetingID, tokens: [RecognizedToken],
                  segments: [DiarizationSegment], captureDurationMS: Int) async throws -> TranscriptParts {
        try await assemble(meetingID: meetingID, tokens: tokens, segments: segments)
    }
}

/// Only preinstalled, local file URLs. Never fetch or repair a missing model.
public protocol ModelAssetCatalog: Sendable {
    func url(for asset: SpeechAsset) -> URL?
    func readiness() async -> SpeechReadiness
}

/// Basic file preflight. A native loader can provide stronger validation.
public struct LocalModelAssets: ModelAssetCatalog {
    private let files: [SpeechAsset: URL]
    public init(files: [SpeechAsset: URL]) { self.files = files }

    public func url(for asset: SpeechAsset) -> URL? {
        guard let file = files[asset], file.isFileURL, file.host?.isEmpty != false else { return nil }
        return file
    }

    public func readiness() async -> SpeechReadiness {
        for asset in [SpeechAsset.liveRecognition, .finalRecognition, .segmentation, .embedding] {
            guard files[asset] != nil else { return .unavailable(.missingAsset(asset)) }
            guard let file = url(for: asset) else { return .unavailable(.invalidAsset(asset)) }
            guard FileManager.default.fileExists(atPath: file.path) else {
                return .unavailable(.missingAsset(asset))
            }
            guard let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey]),
                  info.isRegularFile == true, info.isReadable == true, (info.fileSize ?? 0) > 0 else {
                return .unavailable(.invalidAsset(asset))
            }
        }
        return .ready
    }
}
