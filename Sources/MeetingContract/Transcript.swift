/// All offsets are integer milliseconds from capture start, start inclusive
/// and end exclusive. Missing bounds carry no inferred precision.
public typealias WordID = String
public typealias TurnID = String

public enum TimingQuality: String, Sendable, Codable, Equatable {
    case word, segment, unknown
}

public struct Word: Sendable, Codable, Equatable {
    public let id: WordID
    public let text: String
    public let startMS: Int?
    public let endMS: Int?
    public let timingQuality: TimingQuality

    public init(id: WordID, text: String, startMS: Int? = nil, endMS: Int? = nil,
                timingQuality: TimingQuality = .unknown) {
        self.id = id
        self.text = text
        self.startMS = startMS
        self.endMS = endMS
        self.timingQuality = timingQuality
    }
}

/// An opaque voice key. Compare only within a single meeting.
public struct SpeakerID: RawRepresentable, Sendable, Hashable, Codable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
}

public enum AttributionStatus: String, Sendable, Codable, Equatable {
    case resolved, unresolved, overlap
}

public enum ReviewReason: String, Sendable, Codable, Hashable {
    case lowCoverage, narrowLead, overlap, tooShortForVoiceCheck, invalidTiming
    case draftFinalDisagreement, unclearWords, insufficientEvidence, ambiguousMapping
}

public struct Turn: Sendable, Codable, Equatable {
    public let id: TurnID
    public let startMS: Int?
    public let endMS: Int?
    public let wordIDs: [WordID]
    public let text: String
    public let speakerID: SpeakerID?
    public let status: AttributionStatus
    public let overlap: Bool
    public let wordReviewReasons: [ReviewReason]
    public let speakerReviewReasons: [ReviewReason]

    public init(id: TurnID, startMS: Int? = nil, endMS: Int? = nil, wordIDs: [WordID] = [],
                text: String, speakerID: SpeakerID? = nil, status: AttributionStatus,
                overlap: Bool = false, wordReviewReasons: [ReviewReason] = [],
                speakerReviewReasons: [ReviewReason] = []) {
        self.id = id
        self.startMS = startMS
        self.endMS = endMS
        self.wordIDs = wordIDs
        self.text = text
        self.speakerID = status == .resolved ? speakerID : nil
        self.status = status == .resolved && speakerID == nil ? .unresolved : status
        self.overlap = overlap || status == .overlap
        self.wordReviewReasons = wordReviewReasons
        if self.status != .resolved && speakerReviewReasons.isEmpty {
            self.speakerReviewReasons = [status == .overlap ? .overlap : .insufficientEvidence]
        } else {
            self.speakerReviewReasons = speakerReviewReasons
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: c.decode(TurnID.self, forKey: .id),
                      startMS: c.decodeIfPresent(Int.self, forKey: .startMS),
                      endMS: c.decodeIfPresent(Int.self, forKey: .endMS),
                      wordIDs: c.decode([WordID].self, forKey: .wordIDs),
                      text: c.decode(String.self, forKey: .text),
                      speakerID: c.decodeIfPresent(SpeakerID.self, forKey: .speakerID),
                      status: c.decode(AttributionStatus.self, forKey: .status),
                      overlap: c.decode(Bool.self, forKey: .overlap),
                      wordReviewReasons: c.decode([ReviewReason].self, forKey: .wordReviewReasons),
                      speakerReviewReasons: c.decode([ReviewReason].self, forKey: .speakerReviewReasons))
    }

    /// Stable sort of known starts only. Untimed fragments keep their original slots.
    public static func ordered(_ source: [Turn]) -> [Turn] {
        orderedByStart(source, \.startMS)
    }

    package static func covering(_ words: [Word], with turns: [Turn]) -> [Turn] {
        var covered = Set(turns.flatMap(\.wordIDs))
        var ids = Set(turns.map(\.id))
        var result = turns
        for word in words where covered.insert(word.id).inserted {
            var id = "unresolved-\(word.id)"
            while !ids.insert(id).inserted { id += "-" }
            result.append(Turn(id: id, startMS: word.startMS, endMS: word.endMS,
                               wordIDs: [word.id], text: word.text, status: .unresolved,
                               speakerReviewReasons: [.insufficientEvidence]))
        }
        return ordered(result)
    }
}

private func orderedByStart<T>(_ source: [T], _ start: KeyPath<T, Int?>) -> [T] {
    let timed = source.indices.filter { source[$0][keyPath: start] != nil }
    var result = source
    let sorted = timed.sorted { source[$0][keyPath: start]! < source[$1][keyPath: start]! }
    for (slot, index) in zip(timed, sorted) { result[slot] = source[index] }
    return result
}

public enum GapReason: String, Sendable, Codable, Equatable {
    case interruption, inputLost, bufferLoss, recognitionFailed, attributionFailed
}

public struct Gap: Sendable, Codable, Equatable {
    public let startMS: Int?
    public let endMS: Int?
    public let reason: GapReason

    public init(startMS: Int? = nil, endMS: Int? = nil, reason: GapReason) {
        self.startMS = startMS
        self.endMS = endMS
        self.reason = reason
    }
}

/// Use a fixed stage name only. Stages may overlap on the same monotonic clock.
public struct StageTiming: Sendable, Codable, Equatable {
    public let stage: String
    public let startMS: Int
    public let endMS: Int

    public init(stage: String, startMS: Int, endMS: Int) {
        self.stage = stage
        self.startMS = startMS
        self.endMS = endMS
    }
}

public enum TerminalStatus: String, Sendable, Codable, Equatable {
    case complete, empty, partial
}

/// Construction and decoding order words and turns by known start, preserving
/// emission order for ties and the slots of untimed items. Each uncovered word
/// gets its own unresolved turn with no speaker and insufficientEvidence.
public struct OriginalTranscript: Sendable, Codable, Equatable {
    public let meetingID: MeetingID
    public let revision: Int
    public let status: TerminalStatus
    public let durationMS: Int
    public let words: [Word]
    public let turns: [Turn]
    public let speakerIDs: [SpeakerID]
    public let gaps: [Gap]
    public let configurationID: String
    public let stageTimings: [StageTiming]

    public init(meetingID: MeetingID, revision: Int = 1, status: TerminalStatus, durationMS: Int,
                words: [Word], turns: [Turn], speakerIDs: [SpeakerID], gaps: [Gap] = [],
                configurationID: String, stageTimings: [StageTiming] = []) {
        self.meetingID = meetingID
        self.revision = revision
        self.status = status
        self.durationMS = durationMS
        self.words = orderedByStart(words, \.startMS)
        self.turns = Turn.covering(words, with: turns)
        self.speakerIDs = speakerIDs
        self.gaps = gaps
        self.configurationID = configurationID
        self.stageTimings = stageTimings
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(meetingID: c.decode(MeetingID.self, forKey: .meetingID),
                      revision: c.decode(Int.self, forKey: .revision),
                      status: c.decode(TerminalStatus.self, forKey: .status),
                      durationMS: c.decode(Int.self, forKey: .durationMS),
                      words: c.decode([Word].self, forKey: .words),
                      turns: c.decode([Turn].self, forKey: .turns),
                      speakerIDs: c.decode([SpeakerID].self, forKey: .speakerIDs),
                      gaps: c.decode([Gap].self, forKey: .gaps),
                      configurationID: c.decode(String.self, forKey: .configurationID),
                      stageTimings: c.decode([StageTiming].self, forKey: .stageTimings))
    }
}
