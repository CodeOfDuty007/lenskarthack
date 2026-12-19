import Foundation
import MeetingContract
import MeetingTestSupport
import Testing

@Suite("Phase 0 test-provider evidence only")
struct ProviderEvidenceTests {
    private let request = SessionStart(meetingID: MeetingID(), localStart: Date(timeIntervalSince1970: 0),
                                       timeZoneID: "Asia/Kolkata", configurationID: "script")
    private let first = SpeakerID(rawValue: "v1")
    private let second = SpeakerID(rawValue: "v2")

    private func snapshot(_ sequence: Int, _ draft: String) -> LiveSnapshot {
        LiveSnapshot(meetingID: request.meetingID, sequence: sequence, elapsedMS: sequence * 100,
                     micLevel: 0.3, stableText: "Quote ", draftText: draft)
    }

    /// Hand-built case D evidence. No ASR, voice matching or notes generation.
    private func evidence(unresolved: Bool = false, gaps: [Gap] = []) -> OriginalTranscript {
        let turns = [
            Turn(id: "T02", text: "Main Kabir hoon. Haan, main vendor quote Friday tak bhej dunga.",
                 speakerID: first, status: .resolved),
            Turn(id: "T05", text: "Quote Friday ko?", speakerID: second, status: .resolved),
            Turn(id: "T06", text: "Friday nahi. Monday tak bhejunga.",
                 speakerID: unresolved ? nil : first, status: unresolved ? .unresolved : .resolved,
                 speakerReviewReasons: unresolved ? [.narrowLead] : [])
        ]
        return OriginalTranscript(meetingID: request.meetingID, status: gaps.isEmpty ? .complete : .partial,
                                  durationMS: 12_000, words: [], turns: turns, speakerIDs: [first, second],
                                  gaps: gaps, configurationID: request.configurationID)
    }

    private func run(_ session: any SpeechSession) async throws -> [SpeechEvent] {
        try await session.start(request)
        await session.requestStop()
        await session.requestStop()
        var received: [SpeechEvent] = []
        for await event in session.events { received.append(event) }
        await session.cleanup(request.meetingID)
        return received
    }

    @Test("Replace — two complete caption windows revise one date")
    func replace() async throws {
        let original = snapshot(1, "due Friday")
        let revision = snapshot(2, "due Monday")
        let terminal = SpeechEvent.terminal(meetingID: request.meetingID, outcome: .complete(evidence()))
        let events = try await run(ScriptedSpeechSession(snapshots: [original, revision],
                                                         afterStop: [terminal]))
        var visible = ""
        var displays: [String] = []
        for case .snapshot(let next) in events {
            visible = next.stableText + next.draftText
            displays.append(visible)
        }
        #expect(displays == ["Quote due Friday", "Quote due Monday"])
        #expect(visible == "Quote due Monday")
    }

    @Test("Attribute — contract preserves two voices and the negated correction")
    func attribute() throws {
        let result = evidence()
        #expect(result.turns.map(\.id) == ["T02", "T05", "T06"])
        let promise = try #require(result.turns.first { $0.id == "T02" })
        let question = try #require(result.turns.first { $0.id == "T05" })
        let correction = try #require(result.turns.first { $0.id == "T06" })
        #expect(promise.text.contains("Friday"))
        #expect(question.text == "Quote Friday ko?")
        #expect(correction.text == "Friday nahi. Monday tak bhejunga.")
        #expect(result.turns.allSatisfy { $0.status == .resolved })
        #expect(promise.speakerID == first && question.speakerID == second)
        #expect(correction.speakerID == promise.speakerID && correction.speakerID != question.speakerID)
    }

    @Test("Withhold — unresolved T06 supplies no settled speaker for the date")
    func withhold() throws {
        let resolved = evidence()
        let uncertain = evidence(unresolved: true)
        #expect(uncertain.turns.map(\.text) == resolved.turns.map(\.text))
        #expect(uncertain.turns.prefix(2) == resolved.turns.prefix(2))
        let correction = try #require(uncertain.turns.first { $0.id == "T06" })
        #expect(correction.speakerID == nil)
        #expect(correction.status == .unresolved)
        #expect(correction.speakerReviewReasons == [.narrowLead])
        #expect(correction.wordReviewReasons.isEmpty)
    }

    @Test("Order — double Stop, late draft, foreign results and duplicate terminal")
    func order() async throws {
        let id = request.meetingID
        let oldID = MeetingID()
        let old = OriginalTranscript(meetingID: oldID, status: .empty, durationMS: 0, words: [],
                                     turns: [], speakerIDs: [], configurationID: request.configurationID)
        let good = SpeechEvent.terminal(meetingID: id, outcome: .complete(evidence()))
        let live = snapshot(2, "current")
        let session = ScriptedSpeechSession(snapshots: [live, snapshot(1, "stale")], afterStop: [
            .snapshot(snapshot(3, "late")),
            .terminal(meetingID: oldID, outcome: .complete(old)),
            .terminal(meetingID: id, outcome: .complete(old)),
            good, good
        ])
        let events = try await run(session)
        #expect(events == [.snapshot(live), good])
    }

    @Test("Recover — an explicit capture gap distinguishes partial from complete speech")
    func recover() async throws {
        let gaps = [Gap(startMS: 11_000, reason: .interruption)]
        let partial = evidence(gaps: gaps)
        let interrupted = SpeechEvent.terminal(meetingID: request.meetingID, outcome: .partial(partial, gaps: gaps))
        let normal = SpeechEvent.terminal(meetingID: request.meetingID, outcome: .complete(evidence()))
        let events = try await run(ScriptedSpeechSession(afterStop: [interrupted, normal]))
        #expect(events == [interrupted])
        #expect(partial.status == .partial && partial.gaps == gaps)
        #expect(partial.turns == evidence().turns)
        #expect(evidence().status == .complete && evidence().gaps.isEmpty)
    }
}
