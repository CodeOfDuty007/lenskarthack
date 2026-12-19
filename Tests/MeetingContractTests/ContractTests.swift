import Foundation
import MeetingContract
import Testing

private func roundTrip<T: Codable & Equatable & Sendable>(_ value: T) throws {
    let data = try JSONEncoder().encode(value)
    let copy = try JSONDecoder().decode(T.self, from: data)
    #expect(copy == value)
}

@Test func roundTripSessionAndEvents() throws {
    let id = MeetingID()
    let start = SessionStart(meetingID: id, localStart: Date(timeIntervalSince1970: 100),
                             timeZoneID: "Asia/Kolkata", configurationID: "local")
    try roundTrip(start)
    try roundTrip(SpeechReadiness.ready)
    try roundTrip(SpeechReadiness.unavailable(.missingAsset(.embedding)))
    let draft = LiveSnapshot(meetingID: id, sequence: 1, elapsedMS: 120, micLevel: 0.6,
                             stableText: "हाँ", draftText: " one")
    let voice = SpeakerID(rawValue: "v")
    let words = [Word(id: "w1", text: "हाँ", startMS: 0, endMS: 100, timingQuality: .word),
                 Word(id: "w2", text: " one", startMS: 100, endMS: 300, timingQuality: .segment),
                 Word(id: "w3", text: " नहीं")]
    let turns = [
        Turn(id: "a", startMS: 0, endMS: 100, wordIDs: ["w1"], text: "हाँ",
             speakerID: voice, status: .resolved),
        Turn(id: "b", wordIDs: ["w2", "w3"], text: " one नहीं", status: .overlap,
             wordReviewReasons: [.draftFinalDisagreement], speakerReviewReasons: [.overlap])
    ]
    let gaps = [Gap(startMS: 400, endMS: 450, reason: .bufferLoss),
                Gap(startMS: 500, reason: .interruption)]
    let partial = OriginalTranscript(meetingID: id, status: .partial, durationMS: 600,
                                     words: words, turns: turns, speakerIDs: [voice], gaps: gaps,
                                     configurationID: start.configurationID,
                                     stageTimings: [.init(stage: "capture", startMS: 0, endMS: 600)])
    let empty = OriginalTranscript(meetingID: id, status: .empty, durationMS: 0, words: [],
                                   turns: [], speakerIDs: [], configurationID: start.configurationID)
    try roundTrip(SpeechEvent.snapshot(draft))
    try roundTrip(SpeechEvent.progress(meetingID: id, stage: "alignment"))
    let outcomes: [TerminalOutcome] = [
        .complete(empty), .partial(partial, gaps: gaps), .cancelled,
        .failed(.attributionFailed, partial: partial), .failed(.captureFailed, partial: nil)
    ]
    for outcome in outcomes {
        try roundTrip(SpeechEvent.terminal(meetingID: id, outcome: outcome))
    }
}

@Test func orderingPreservesUntimedSlotsTiesAndBriefOverlap() {
    func turn(_ id: String, _ start: Int?, _ end: Int?) -> Turn {
        Turn(id: id, startMS: start, endMS: end, text: id, status: .unresolved)
    }
    let source = [turn("late", 90, 120), turn("u1", nil, nil), turn("z", 1, 100),
                  turn("a", 1, 5), turn("u2", nil, 80), turn("brief", 2, 3)]
    let transcript = OriginalTranscript(meetingID: MeetingID(), status: .complete, durationMS: 120,
                                        words: [], turns: source, speakerIDs: [], configurationID: "local")
    #expect(transcript.turns == [source[2], source[1], source[3], source[5], source[4], source[0]])
    #expect(Turn.ordered(transcript.turns) == transcript.turns)
}

@Test func uncertainVoiceNeverBorrowsAnIDOrAWordReason() {
    let turn = Turn(id: "a", text: "नहीं", speakerID: .init(rawValue: "v"), status: .unresolved,
                    wordReviewReasons: [.unclearWords])
    #expect(turn.speakerID == nil)
    #expect(turn.wordReviewReasons == [.unclearWords])
    #expect(turn.speakerReviewReasons == [.insufficientEvidence])
    let missing = Turn(id: "b", text: "yes", status: .resolved)
    #expect(missing.status == .unresolved)
    #expect(missing.speakerReviewReasons == [.insufficientEvidence])
    let overlap = Turn(id: "c", text: "no", status: .overlap)
    #expect(overlap.overlap && overlap.speakerID == nil)
    #expect(overlap.speakerReviewReasons == [.overlap])
}
