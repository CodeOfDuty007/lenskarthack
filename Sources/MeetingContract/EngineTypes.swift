// Contract v1.1 — assignment A internal engine data (not consumed by teammate B).
// Applied by the orchestrator on behalf of C1 (sole writer of MeetingContract) to unblock
// parallel work on recognizer and diarizer adapters. Offsets are integer milliseconds from
// capture start, start inclusive, end exclusive; unknown timing stays nil.

/// One token produced by a recognizer (Whisper Base draft or Turbo final), before word IDs exist.
public struct RecognizedToken: Sendable, Codable, Equatable {
    public var text: String
    public var startMS: Int?
    public var endMS: Int?
    public var timing: TimingQuality
    /// Local decoder signal. Missing for older traces or when there is no
    /// warning. Persisted turns use the existing unclearWords review reason.
    public var uncertainWording: Bool?
    public init(text: String, startMS: Int? = nil, endMS: Int? = nil, timing: TimingQuality) {
        self.text = text; self.startMS = startMS; self.endMS = endMS; self.timing = timing
    }
}

/// One speaker-activity interval from the diarizer, labelled with the diarizer's local label.
/// Local labels are arbitrary per run and must be reconciled to meeting-local SpeakerIDs.
public struct DiarizationSegment: Sendable, Codable, Equatable {
    public var localSpeaker: String
    public var startMS: Int
    public var endMS: Int
    public init(localSpeaker: String, startMS: Int, endMS: Int) {
        self.localSpeaker = localSpeaker; self.startMS = startMS; self.endMS = endMS
    }
}

/// Automatic count is used for unseen meetings and joiner tests. Known count is a disclosed diagnostic only.
public enum SpeakerCountMode: Sendable, Codable, Equatable {
    case automatic
    case knownDiagnostic(Int)
}
