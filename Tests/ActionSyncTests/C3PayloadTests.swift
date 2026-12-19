import Foundation
import Testing
import ActionSync

@Suite struct C3PayloadTests {
    private let zone = TimeZone(identifier: "Asia/Kolkata")!
    private let privateValues = [
        "turn-private-123", "row-private-456", "This entire transcript sentence must stay local.",
        "voice-382", "speaker-id-private", "audio-private", "embedding-private"
    ]

    private func action() -> ActionItem {
        ActionItem(id: "m1#3#0#abc", meetingID: "m1", meetingTitle: "बैठक",
                   meetingDate: Date(timeIntervalSince1970: 0), summaryRevision: 3,
                   kind: .task, text: "सूची भेजें", owner: "नील", dueText: "कल",
                   dueDate: Date(timeIntervalSince1970: 68_400), dueHasTime: true,
                   evidence: privateValues, done: true, updatedAt: Date(timeIntervalSince1970: 1.125),
                   receipts: [.notion: "private-page", .eventKit: "private-reminder", .aws: "private-version"])
    }

    /// Compare full JSON including keys and nulls without depending on dictionary order.
    private func snapshot<T: Encodable>(_ value: T, _ expected: String) throws {
        let actual = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
        let wanted = try JSONSerialization.jsonObject(with: Data(expected.utf8))
        let lhs = try JSONSerialization.data(withJSONObject: actual, options: .sortedKeys)
        let rhs = try JSONSerialization.data(withJSONObject: wanted, options: .sortedKeys)
        #expect(String(decoding: lhs, as: UTF8.self) == String(decoding: rhs, as: UTF8.self))
    }

    @Test func awsBatchSnapshot() throws {
        let payload = AWSBatchPayload(items: [AWSItemPayload(item: action())])
        try snapshot(payload, """
        {"items":[{"itemId":"m1#3#0#abc","meetingId":"m1","meetingTitle":"बैठक",
        "meetingDate":"1970-01-01T00:00:00.000Z","kind":"task","text":"सूची भेजें",
        "owner":"नील","dueText":"कल","dueDate":"1970-01-01T19:00:00.000Z","dueHasTime":true,
        "done":true,"updatedAt":"1970-01-01T00:00:01.125Z","deleted":false}]}
        """)
    }

    @Test func awsDeleteAndNilFieldsSnapshot() throws {
        var item = action()
        item.owner = nil
        item.dueText = nil
        item.dueDate = nil
        item.dueHasTime = false
        let entry = OutboxEntry(id: 10, destination: .aws, operation: .delete, item: item,
                                nextAttemptAt: item.updatedAt)
        try snapshot(AWSBatchPayload(entries: [entry]), """
        {"items":[{"itemId":"m1#3#0#abc","meetingId":"m1","meetingTitle":"बैठक",
        "meetingDate":"1970-01-01T00:00:00.000Z","kind":"task","text":"सूची भेजें",
        "dueHasTime":false,"done":true,"updatedAt":"1970-01-01T00:00:01.125Z","deleted":true}]}
        """)
        item.deletedAt = item.updatedAt
        #expect(AWSItemPayload(item: item).deleted)
    }

    @Test func notionCreateTimedSnapshot() throws {
        try snapshot(NotionPagePayload.create(item: action(), dataSourceID: "ds", timeZone: zone), """
        {"parent":{"data_source_id":"ds"},"properties":{
          "Name":{"title":[{"type":"text","text":{"content":"सूची भेजें"}}]},
          "Done":{"checkbox":true},
          "Due":{"date":{"start":"1970-01-02T00:30:00+05:30"}},
          "Owner":{"rich_text":[{"type":"text","text":{"content":"नील"}}]},
          "Meeting":{"rich_text":[{"type":"text","text":{"content":"बैठक · 1970-01-01"}}]},
          "Kind":{"select":{"name":"task"}},
          "Source":{"rich_text":[{"type":"text","text":{"content":"Meeting app"}}]}
        }}
        """)
    }

    @Test func notionPatchDateOnlyAndNilOwnerSnapshot() throws {
        var item = action()
        item.kind = .open
        item.owner = nil
        item.done = false
        item.dueHasTime = false
        try snapshot(NotionPagePayload.update(item: item, timeZone: zone), """
        {"properties":{
          "Name":{"title":[{"type":"text","text":{"content":"सूची भेजें"}}]},
          "Done":{"checkbox":false},
          "Due":{"date":{"start":"1970-01-02"}},
          "Owner":{"rich_text":[]},
          "Meeting":{"rich_text":[{"type":"text","text":{"content":"बैठक · 1970-01-01"}}]},
          "Kind":{"select":{"name":"open"}},
          "Source":{"rich_text":[{"type":"text","text":{"content":"Meeting app"}}]}
        }}
        """)
    }

    @Test func notionPatchClearsOldDueDate() throws {
        var item = action()
        item.dueDate = nil
        item.dueHasTime = false
        let payload = NotionPagePayload.update(item: item)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? NSDictionary
        let fields = try #require(object?["properties"] as? NSDictionary)
        let due = try #require(fields["Due"] as? NSDictionary)
        #expect(due["date"] is NSNull)
    }

    @Test func notionArchiveOnlySnapshot() throws {
        try snapshot(NotionPagePayload.archive, #"{"in_trash":true}"#)
    }

    @Test func noPrivateFieldsOrFixtureValuesOnWire() throws {
        let item = action()
        let entry = OutboxEntry(id: 1, destination: .aws, operation: .upsert, item: item,
                                nextAttemptAt: item.updatedAt, lastError: "outbox-private")
        let encoder = JSONEncoder()
        let bodies = try [
            encoder.encode(AWSBatchPayload(entries: [entry])),
            encoder.encode(AWSItemPayload(item: item, operation: .delete)),
            encoder.encode(NotionPagePayload.create(item: item, dataSourceID: "ds")),
            encoder.encode(NotionPagePayload.update(item: item)),
            encoder.encode(NotionPagePayload.archive)
        ]
        let forbidden = privateValues + Array(item.receipts.values) + [
            "outbox-private", "evidence", "receipts", "summaryRevision", "superseded",
            "needsReview", "speakerID", "transcript", "embedding", "audio", "deletedAt"
        ]
        for body in bodies {
            let json = String(decoding: body, as: UTF8.self)
            for marker in forbidden { #expect(!json.localizedCaseInsensitiveContains(marker)) }
        }
    }

    @Test func schemaNamesAndTypes() throws {
        let properties = """
        {"properties":{"Name":{"type":"title"},"Done":{"type":"checkbox"},"Due":{"type":"date"},
        "Owner":{"type":"rich_text"},"Meeting":{"type":"rich_text"},"Kind":{"type":"select"},
        "Source":{"type":"rich_text"},"Other":{"type":"number"}}}
        """
        #expect(try NotionPagePayload.invalidProperties(in: Data(properties.utf8)).isEmpty)
        let broken = properties.replacingOccurrences(of: "Owner", with: "owner")
            .replacingOccurrences(of: "select", with: "multi_select")
        #expect(try NotionPagePayload.invalidProperties(in: Data(broken.utf8)) == ["Owner", "Kind"])
        #expect(try NotionPagePayload.invalidProperties(in: Data(#"{"properties":{}}"#.utf8)) ==
                ["Name", "Done", "Due", "Owner", "Meeting", "Kind", "Source"])
    }

    @Test func longHindiTitlePreservesGraphemes() throws {
        var item = action()
        item.text = String(repeating: "सूची भेजें ", count: 430)
        let payload = NotionPagePayload.update(item: item)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(payload)) as? NSDictionary
        let fields = try #require(object?["properties"] as? NSDictionary)
        let name = try #require(fields["Name"] as? NSDictionary)
        let parts = try #require(name["title"] as? [NSDictionary])
        let strings = parts.compactMap { ($0["text"] as? [String: String])?["content"] }
        #expect(strings.count > 1)
        #expect(strings.allSatisfy { $0.utf16.count <= 2_000 })
        #expect(strings.flatMap { Array($0) } == Array(item.text))
        #expect(strings.joined().utf8.elementsEqual(item.text.utf8))
    }
}
