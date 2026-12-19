import Foundation

/// Created by the caller for one meeting. Never recycle an ID after deletion.
public struct MeetingID: RawRepresentable, Hashable, Sendable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init() { self.init(rawValue: UUID().uuidString) }
}

public struct SessionStart: Sendable, Codable, Equatable {
    public let meetingID: MeetingID
    public let localStart: Date
    public let timeZoneID: String
    public let configurationID: String

    public init(meetingID: MeetingID, localStart: Date, timeZoneID: String, configurationID: String) {
        self.meetingID = meetingID
        self.localStart = localStart
        self.timeZoneID = timeZoneID
        self.configurationID = configurationID
    }
}

public enum SpeechAsset: String, Sendable, Codable, Equatable {
    case liveRecognition, finalRecognition, segmentation, embedding
}

/// Local categories only. Never attach raw model errors, paths or speech.
public enum SpeechFailure: Error, Sendable, Codable, Equatable {
    case microphonePermissionRequired, microphoneDenied, microphoneUnavailable
    case missingAsset(SpeechAsset), invalidAsset(SpeechAsset)
    case captureFailed, recognitionFailed, attributionFailed, duplicateStart
}

public enum SpeechReadiness: Sendable, Codable, Equatable {
    /// Both the microphone and all local assets are available.
    case ready
    case unavailable(SpeechFailure)
}

/// Replace the entire previous display. Sequence strictly increases within a meeting.
public struct LiveSnapshot: Sendable, Codable, Equatable {
    public let meetingID: MeetingID
    public let sequence: Int
    public let elapsedMS: Int
    public let micLevel: Double
    public let stableText: String
    public let draftText: String

    public init(meetingID: MeetingID, sequence: Int, elapsedMS: Int, micLevel: Double,
                stableText: String, draftText: String) {
        self.meetingID = meetingID
        self.sequence = sequence
        self.elapsedMS = elapsedMS
        self.micLevel = micLevel
        self.stableText = stableText
        self.draftText = draftText
    }
}

public enum TerminalOutcome: Sendable, Codable, Equatable {
    /// Includes explicit no-speech results (transcript.status == .empty).
    /// A complete decode can still carry reviewItems and disputed turns.
    case complete(OriginalTranscript)
    /// Surviving final words and at least one reasoned gap. Both gap lists agree.
    case partial(OriginalTranscript, gaps: [Gap])
    case cancelled
    /// A payload can preserve gaps and private review evidence without words.
    /// Live speech followed by no usable final words is recognitionFailed with
    /// an unknown-bounds gap and unconfirmedSpeech. Drafts never supply words.
    case failed(SpeechFailure, partial: OriginalTranscript?)
}

public enum SpeechEvent: Sendable, Codable, Equatable {
    case snapshot(LiveSnapshot)
    case progress(meetingID: MeetingID, stage: String)
    case terminal(meetingID: MeetingID, outcome: TerminalOutcome)

    public var meetingID: MeetingID {
        switch self {
        case .snapshot(let snapshot): return snapshot.meetingID
        case .progress(let id, _), .terminal(let id, _): return id
        }
    }
}

/// Subscribe once. A rejected start produces no terminal for that attempt.
/// On acceptance, snapshots (full replacements) and progress may interleave.
/// Stop closes previews. Capture loss can begin finalisation before Stop.
/// Exactly one terminal, possibly the first event, ends the accepted stream.
/// Use a fresh session and ID after any terminal. Retry a rejected start only
/// after correcting readiness. A duplicate start leaves the active take alone.
public protocol SpeechSession: Sendable {
    var events: AsyncStream<SpeechEvent> { get }
    func readiness() async -> SpeechReadiness
    func start(_ request: SessionStart) async throws
    func requestStop() async
    func cancel() async
    /// Idempotent deletion barrier for this ID, even after terminal delivery.
    /// Cancels pending work and waits for all readers of temporary audio to
    /// return. Invalidate the active ID and await cleanup before confirming
    /// deletion. A cancelled event alone only acknowledges termination.
    func cleanup(_ meetingID: MeetingID) async
}
