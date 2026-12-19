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

    /// Keep raw input available to attribution for timing diagnostics. At the
    /// transcript boundary neither construction nor decoding claims precision
    /// for a missing, negative or empty interval.
    package static func ordered(_ words: [Word]) -> [Word] {
        orderedByStart(words, \.startMS).map { word in
            guard word.timingQuality != .unknown else { return word }
            if let start = word.startMS, let end = word.endMS, start >= 0 && end > start { return word }
            return Word(id: word.id, text: word.text, startMS: word.startMS, endMS: word.endMS)
        }
    }

    package static func hasSpeech(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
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

    package static func covering(_ words: [Word], with emitted: [Turn]) -> [Turn] {
        let turns = ordered(emitted)
        // Insert before the next neighbour in the ordered source words.
        // Blindly appending a missing untimed word would pin it to the tail.
        var owner: [WordID: Int] = [:]
        for (index, turn) in turns.enumerated() {
            for id in turn.wordIDs { owner[id] = index }
        }
        var ids = Set(turns.map(\.id))
        var missing: [Int: [Turn]] = [:]
        var next = turns.count
        for word in words.reversed() {
            if let index = owner[word.id] { next = index; continue }
            var id = "unresolved-\(word.id)"
            while !ids.insert(id).inserted { id += "-" }
            missing[next, default: []].append(Turn(id: id, startMS: word.startMS, endMS: word.endMS,
                wordIDs: [word.id], text: word.text, status: .unresolved,
                speakerReviewReasons: [.insufficientEvidence]))
        }
        guard !missing.isEmpty else { return turns }
        var result: [Turn] = []
        for index in 0...turns.count {
            if let extra = missing[index] { result.append(contentsOf: extra.reversed()) }
            if index < turns.count { result.append(turns[index]) }
        }
        return ordered(result)
    }
}

private func orderedByStart<T>(_ source: [T], _ start: KeyPath<T, Int?>) -> [T] {
    let timed = source.indices.filter { (source[$0][keyPath: start] ?? -1) >= 0 }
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

/// v1.2 local review evidence only. Readings contain private speech. Never
/// export them in diagnostics or treat nearby turns as speaker assignments.
public struct TranscriptReviewItem: Sendable, Codable, Equatable {
    public enum Category: String, Sendable, Codable {
        case negation, weekday, time, number, objectWord, unconfirmedSpeech
    }

    public let id: String
    public let category: Category
    public let recheckWindow: Range<Int>?
    public let draftReading: String
    public let finalReading: String
    public let nearestTurnIDs: [TurnID]

    public init(id: String, category: Category, recheckWindow: Range<Int>? = nil,
                draftReading: String, finalReading: String, nearestTurnIDs: [TurnID] = []) {
        self.id = id
        self.category = category
        self.recheckWindow = recheckWindow
        self.draftReading = draftReading
        self.finalReading = finalReading
        self.nearestTurnIDs = nearestTurnIDs
    }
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
    public let reviewItems: [TranscriptReviewItem]

    package static func validLinks(words: [Word], turns: [Turn], speakers: [SpeakerID],
                                   items: [TranscriptReviewItem]) -> Bool {
        let wordIDs = Set(words.map(\.id))
        let turnIDs = Set(turns.map(\.id))
        let voices = Set(speakers)
        return wordIDs.count == words.count && turnIDs.count == turns.count &&
            voices.count == speakers.count && Set(items.map(\.id)).count == items.count &&
            Set(turns.flatMap(\.wordIDs)) == wordIDs &&
            turns.allSatisfy { $0.speakerID.map(voices.contains) ?? true } &&
            items.allSatisfy { turnIDs.isSuperset(of: $0.nearestTurnIDs) }
    }

    public init(meetingID: MeetingID, revision: Int = 1, status: TerminalStatus, durationMS: Int,
                words: [Word], turns: [Turn], speakerIDs: [SpeakerID], gaps: [Gap] = [],
                configurationID: String, stageTimings: [StageTiming] = [],
                reviewItems: [TranscriptReviewItem] = []) {
        self.meetingID = meetingID
        self.revision = revision
        self.status = status
        self.durationMS = durationMS
        self.words = Word.ordered(words)
        self.turns = Turn.covering(self.words, with: turns)
        self.speakerIDs = speakerIDs
        self.gaps = gaps
        self.configurationID = configurationID
        self.stageTimings = stageTimings
        self.reviewItems = reviewItems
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
                      stageTimings: c.decode([StageTiming].self, forKey: .stageTimings),
                      reviewItems: c.decodeIfPresent([TranscriptReviewItem].self, forKey: .reviewItems) ?? [])
    }
}
