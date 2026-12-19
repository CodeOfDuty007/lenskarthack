import ActionSync
import Foundation
import Testing

private let zone = TimeZone(identifier: "Asia/Kolkata")!
private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
private let meeting = instant("2026-01-06T09:30:00+05:30") // Tuesday

private let fiction = """
    {"category":"task","text":"Send the vendor quote","owner":"voice-02","due":"Monday tak","evidence":[2,6],"review":false},
    {"category":"dropped","text":"Airport kiosk","evidence":[8]},
    {"category":"task","text":"Review the cost sheet","namedOwner":"Meera","due":"Thursday subah das baje","evidence":[3,7]},
    {"category":"open","text":"Verify signage","evidence":[9]},
    {"category":"decision","text":"Approve Jaipur pilot for ₹50,000","evidence":[8]},
    {"category":"review","text":"Unresolved question"}
    """

private func record(_ items: String = fiction, revision: Int = 1, id: String = "m") -> Data {
    Data("""
    {"id":"\(id)","date":\(meeting.timeIntervalSinceReferenceDate),"timeZone":"Asia/Kolkata",
     "revision":\(revision),"summaryRevision":\(revision),"knownSpeakerIDs":["voice-02","voice-03"],
     "original":[{"text":"private row","sourceSpeakerID":"voice-03"}],
     "changes":[{"alias":{"_0":"voice-02","_1":"Old name"}},{"turnText":{"_0":"r1","_1":"private edit"}},
                {"alias":{"_0":"voice-02","_1":"Kabir"}}],
     "summary":{"overview":"private overview","items":[\(items)]}}
    """.utf8)
}

private func decoded(_ data: Data = record()) throws -> ChecklistImport {
    try #require(try ChecklistImporter.decode(data, now: meeting))
}

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("C2-\(UUID().uuidString)", isDirectory: true)
}

struct C2ImporterTests {
    @Test func caseDSavedSummaryOnly() throws {
        let summary = try decoded()
        #expect(summary.items.map(\.kind) == [.task, .task, .open, .decision])
        let quote = summary.items[0]
        #expect(quote.text == "Send the vendor quote")
        #expect(quote.owner == "Kabir")
        #expect(quote.evidence == ["2", "6"])
        #expect(quote.dueText == "Monday tak")
        #expect(quote.dueDate == instant("2026-01-12T00:00:00+05:30"))
        #expect(!quote.dueHasTime)
        let cost = summary.items[1]
        #expect(cost.owner == "Meera")
        #expect(cost.text == "Review the cost sheet")
        #expect(cost.dueDate == instant("2026-01-08T10:00:00+05:30"))
        #expect(cost.dueHasTime)
        #expect(cost.id.hasPrefix("m#1#2#"))
        let open = summary.items[2]
        #expect(open.text == "Verify signage")
        #expect(open.owner == nil && open.dueText == nil && open.dueDate == nil)
        #expect(summary.items.allSatisfy { !$0.needsReview })
        let saved = String(decoding: try JSONEncoder().encode(summary.items), as: UTF8.self)
        for excluded in ["kiosk", "private", "voice-", "Old name", "Unresolved question"] {
            #expect(!saved.contains(excluded))
        }
    }

    @Test func stableIDsIncludePositionTextMeetingAndRevision() throws {
        let same = #"{"category":"task","text":"भेजो"}"#
        let pair = try decoded(record(same + "," + same))
        let id = pair.items[0].id
        #expect(pair.items[1].id != id)
        #expect(try decoded(record(same)).items[0].id == id)
        #expect(try decoded(record(same, id: "other")).items[0].id != id)
        #expect(try decoded(record(same, revision: 2)).items[0].id != id)
        #expect(try decoded(record(same.replacingOccurrences(of: "भेजो", with: "रुको"))).items[0].id != id)
    }

    @Test func reviewAndUnresolvedOwnersStayLocal() throws {
        let summary = try decoded(record("""
        {"category":"task","text":"One","owner":"voice-03"},
        {"category":"task","text":"Two","dateNeedsReview":true,"due":"Thursday"},
        {"category":"open","text":"Three","review":true},
        {"category":"task","text":"Four","due":"  kal tak  "},
        {"category":"task","text":"Five","owner":"unmapped"}
        """))
        #expect(summary.items.count == 5)
        #expect(summary.items.allSatisfy { $0.needsReview && $0.owner == nil && $0.dueDate == nil })
        #expect(summary.items[3].dueText == "  kal tak  ")
    }

    @Test func missingOptionalFieldsAndStaleNotes() throws {
        #expect(try ChecklistImporter.decode(Data("{}".utf8)) == nil)
        let data = Data("""
        {"id":"m","date":"2026-01-06T04:00:00Z","summarySources":[["t3"]],
         "summary":{"items":[{"text":"Call","category":"TASK","due":"Monday"},{},{"text":"Other"}]}}
        """.utf8)
        let summary = try decoded(data)
        #expect(summary.summaryRevision == 0)
        #expect(summary.items.count == 1)
        #expect(summary.items[0].evidence == ["t3"])
        #expect(summary.items[0].needsReview)
        #expect(try ChecklistImporter.decode(data, fallbackTimeZone: zone)?.items[0].dueDate != nil)
        for extra in ["", #","isPartial":true,"summary":{"items":[]}"#, #","revision":3,"summaryRevision":2,"summary":{"items":[]}"#] {
            let skipped = Data("{\"id\":\"m\",\"date\":0\(extra)}".utf8)
            #expect(try ChecklistImporter.decode(skipped) == nil)
        }
    }

    @Test func directoryScanReadOnly() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try ChecklistImporter.scan(directory: dir).meetings.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("one.json")
        try record().write(to: file)
        try record().write(to: dir.appendingPathComponent("skip.txt"))
        try Data("{".utf8).write(to: dir.appendingPathComponent("bad.json"))
        let scan = try ChecklistImporter.scan(directory: dir)
        #expect(scan.meetings.count == 1)
        #expect(scan.failedFileCount == 1)
        #expect(try Data(contentsOf: file) == record())
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 3)
    }
}

struct C2DueTests {
    @Test func weekdayAndClockForms() {
        for day in ["Thursday", "guruvaar", "brihaspativaar", "गुरुवार", "बृहस्पतिवार"] {
            for wording in ["10 am", "at 10:00", "by 10am", "subah das baje tak", "सुबह दस बजे तक",
                            "को सुबह १० बजे", "10 a.m.", "ten AM"] {
                let due = DuePolicy.parse(day + " " + wording, meetingDate: meeting, timeZone: zone)
                #expect(due.dueDate == instant("2026-01-08T10:00:00+05:30"), "\(day) \(wording)")
                #expect(due.dueHasTime && !due.needsReview)
            }
        }
        for day in ["by Monday", "Monday tak", "next Monday", "somvar", "somvaar", "सोमवार तक"] {
            let due = DuePolicy.parse(day, meetingDate: meeting, timeZone: zone)
            #expect(due.dueDate == instant("2026-01-12T00:00:00+05:30"))
            #expect(!due.dueHasTime && !due.needsReview)
        }
    }

    @Test func calendarAndMeridiem() {
        for (text, expected) in [("tomorrow 12 am", "2026-01-07T00:00:00+05:30"),
                                 ("by 10 am on Thursday", "2026-01-08T10:00:00+05:30"),
                                 ("next Tuesday", "2026-01-13T00:00:00+05:30"),
                                 ("aaj 12 pm", "2026-01-06T12:00:00+05:30"),
                                 ("Wednesday 5:45 pm", "2026-01-07T17:45:00+05:30"),
                                 ("शुक्रवार शाम पाँच बजे", "2026-01-09T17:00:00+05:30"),
                                 ("शनिवार 16:00", "2026-01-10T16:00:00+05:30"),
                                 ("ravivaar", "2026-01-11T00:00:00+05:30")] {
            #expect(DuePolicy.parse(text, meetingDate: meeting, timeZone: zone).dueDate == instant(expected))
        }
        let late = instant("2026-01-06T22:00:00Z")
        #expect(DuePolicy.parse("tomorrow", meetingDate: late, timeZone: zone).dueDate == instant("2026-01-08T00:00:00+05:30"))
    }

    @Test func ambiguityNeedsReview() {
        for text in ["kal", "कल तक", "kal 10 am", "Thursday das baje", "Monday or Tuesday",
                     "Friday 10", "Friday 25:00", "Friday at 4:60 pm", "Friday 14 am", "today 9 am",
                     "by", "next week", "10 am", "subah das baje", "tomorrow morning", "soon", "Thursday .7 am"] {
            let result = DuePolicy.parse(text, meetingDate: meeting, timeZone: zone)
            #expect(result.dueDate == nil && !result.dueHasTime && result.needsReview, "\(text)")
        }
        #expect(!DuePolicy.parse(nil, meetingDate: meeting, timeZone: zone).needsReview)
    }

    @Test func daylightSavingGapAndFold() throws {
        let ny = try #require(TimeZone(identifier: "America/New_York"))
        for (date, time) in [("2026-03-07T15:00:00Z", "tomorrow 2:30 am"),
                             ("2026-10-31T15:00:00Z", "tomorrow 1:30 am")] {
            let result = DuePolicy.parse(time, meetingDate: instant(date), timeZone: ny)
            #expect(result.needsReview && result.dueDate == nil)
        }
    }
}

private final class Notifications: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ChecklistStore.Change] = []
    func append(_ change: ChecklistStore.Change) { lock.withLock { values.append(change) } }
    var changes: [ChecklistStore.Change] { lock.withLock { values } }
}

struct C2StoreTests {
    @Test func reimportPreservesUserChangesAcrossLaunches() async throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("actions.json")
        let log = Notifications()
        let store = try ChecklistStore(fileURL: url) { log.append($0) }
        let summary = try decoded()
        let id = summary.items[0].id
        try await store.upsert(summary)
        try await store.upsert(summary)
        #expect(log.changes.count == 4)
        #expect(log.changes.allSatisfy { $0.destinations.isEmpty })
        #expect(log.changes.allSatisfy { $0.operation == nil })
        try await store.toggleDone(id: id)
        try await store.edit(id: id, text: "Check quote", owner: "Riya", dueText: "  tomorrow 9 am  ")
        try await store.setDestination(.notion, enabled: true, for: "m")
        try await store.recordReceipt("page", for: id, destination: .notion)
        let count = log.changes.count
        #expect(count == 10)
        let loaded = try ChecklistStore(fileURL: url) { log.append($0) }
        try await loaded.upsert(try decoded())
        let active = await loaded.list()
        #expect(active.count == 4)
        let quote = try #require(active.first { $0.id == id })
        #expect(quote.done)
        #expect(quote.text == "Check quote" && quote.owner == "Riya")
        #expect(quote.dueText == "  tomorrow 9 am  ")
        #expect(quote.dueDate == instant("2026-01-07T09:00:00+05:30"))
        #expect(quote.dueHasTime)
        #expect(quote.receipts[.notion] == "page")
        #expect(await loaded.destinations(for: "m") == [.notion])
        #expect(log.changes.count == count)
        try await loaded.edit(id: id, text: quote.text, owner: nil, dueText: nil)
        let edited = await loaded.list().first { $0.id == id }
        #expect(edited?.owner == nil && edited?.dueDate == nil && edited?.dueHasTime == false)
    }

    @Test func supersessionAndEmptyRevisionAreDurable() async throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("actions.json")
        let log = Notifications()
        let store = try ChecklistStore(fileURL: url) { log.append($0) }
        let summary = try decoded()
        try await store.upsert(summary)
        try await store.setDestination(.aws, enabled: true, for: "m")
        try await store.upsert(decoded(record(id: "other")))
        let latest = try decoded(record(#"{"text":"Follow up","category":"task"}"#, revision: 2))
        try await store.upsert(latest)
        #expect(log.changes.filter { $0.operation == .delete && $0.destinations == [.aws] }.count == 3)
        #expect(log.changes.last?.operation == .upsert)
        try await store.upsert(summary)
        let groups = await store.byMeeting()
        #expect(groups["other"]?.count == 4)
        #expect(groups["m"] == latest.items)
        #expect(await store.list(includeInactive: true).filter { $0.superseded }.count == 4)
        await #expect(throws: ChecklistStore.StoreError.inactiveItem) {
            try await store.toggleDone(id: summary.items[0].id)
        }
        try await store.upsert(decoded(record("", revision: 3)))
        let loaded = try ChecklistStore(fileURL: url)
        try await loaded.upsert(decoded(record(revision: 2)))
        #expect(await loaded.byMeeting()["m"] == nil)
        #expect(await loaded.list(includeInactive: true).count == 9)
        try await loaded.deleteMeeting("m", now: meeting)
        try await loaded.upsert(decoded(record(revision: 4)))
        let history = await loaded.list(includeInactive: true)
        #expect(history.filter { $0.deletedAt == meeting }.count == 5)
        #expect(await loaded.list().count == 4)
    }

    @Test func reviewAndDeliveryGate() async throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = Notifications()
        let store = try ChecklistStore(fileURL: dir.appendingPathComponent("actions.json")) { log.append($0) }
        let summary = try decoded(record(#"{"category":"task","text":"Call","due":"kal"}"#))
        let id = summary.items[0].id
        try await store.upsert(summary)
        try await store.setDestination(.eventKit, enabled: true, for: "m")
        #expect(log.changes.last?.operation == nil)
        try await store.edit(id: id, text: "Call", owner: nil, dueText: "Monday by 10 am")
        #expect(log.changes.last?.item.needsReview == true)
        try await store.confirmReview(id: id)
        try await store.upsert(summary)
        #expect(log.changes.last?.operation == .upsert)
        #expect(log.changes.last?.destinations == [.eventKit])
        #expect(await store.list().first?.needsReview == false)
        try await store.edit(id: id, text: "Call", owner: nil, dueText: "कल")
        #expect(log.changes.last?.operation == nil)
        #expect(log.changes.last?.item.needsReview == true)
        try await store.deleteMeeting("m")
        #expect(log.changes.last?.operation == .delete)
        #expect(await store.list().isEmpty)
        #expect(await store.list(includeInactive: true).first?.deletedAt != nil)
        let count = log.changes.count
        try await store.deleteMeeting("m")
        #expect(log.changes.count == count)
    }

    @Test func groupingAndInvalidChanges() async throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try ChecklistStore(fileURL: dir.appendingPathComponent("actions.json"))
        let summary = try decoded()
        try await store.upsert(summary)
        let days = await store.byDueDate()
        #expect(days[nil]?.count == 2)
        #expect(days[DateComponents(year: 2026, month: 1, day: 12)]?.first?.owner == "Kabir")
        #expect(days[DateComponents(year: 2026, month: 1, day: 8)]?.first?.owner == "Meera")
        await #expect(throws: ChecklistStore.StoreError.informationalDecision) {
            try await store.toggleDone(id: summary.items[3].id)
        }
        await #expect(throws: ChecklistStore.StoreError.blankText) {
            try await store.edit(id: summary.items[0].id, text: " ", owner: nil, dueText: nil)
        }
        #expect(await store.list() == summary.items)
    }

    @Test func failedWriteDoesNotPublishOrMutate() async throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("actions.json")
        let log = Notifications()
        let store = try ChecklistStore(fileURL: url) { log.append($0) }
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await store.upsert(decoded()) }
        #expect(log.changes.isEmpty)
        #expect(await store.list().isEmpty)
        try FileManager.default.removeItem(at: url)
        let bad = Data("invalid".utf8)
        try bad.write(to: url)
        #expect(throws: DecodingError.self) { _ = try ChecklistStore(fileURL: url) }
        #expect(try Data(contentsOf: url) == bad)
    }
}
