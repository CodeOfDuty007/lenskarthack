import Foundation

/// Wire types deliberately hold no ActionItem, outbox metadata or local references.
public struct AWSItemPayload: Encodable, Equatable, Sendable {
    public let itemId: String
    public let meetingId: String
    public let meetingTitle: String
    public let meetingDate: String
    public let kind: String
    public let text: String
    public let owner: String?
    public let dueText: String?
    public let dueDate: String?
    public let dueHasTime: Bool
    public let done: Bool
    public let updatedAt: String
    public let deleted: Bool

    public init(item: ActionItem, operation: OutboxOperation = .upsert) {
        let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        itemId = item.id
        meetingId = item.meetingID
        meetingTitle = item.meetingTitle
        meetingDate = iso.format(item.meetingDate)
        kind = item.kind.rawValue
        text = item.text
        owner = item.owner
        dueText = item.dueText
        dueDate = item.dueDate.map(iso.format)
        dueHasTime = item.dueHasTime
        done = item.done
        updatedAt = iso.format(item.updatedAt)
        deleted = operation == .delete || item.deletedAt != nil
    }
}

public struct AWSBatchPayload: Encodable, Equatable, Sendable {
    public let items: [AWSItemPayload]

    public init(items: [AWSItemPayload]) { self.items = items }

    public init(entries: [OutboxEntry]) {
        items = entries.map { AWSItemPayload(item: $0.item, operation: $0.operation) }
    }
}

/// The same seven property names and types are used for schema checks and writes.
public struct NotionPagePayload: Encodable, Sendable {
    private enum Field: String, CaseIterable {
        case name = "Name", done = "Done", due = "Due", owner = "Owner"
        case meeting = "Meeting", kind = "Kind", source = "Source"

        var type: String {
            switch self {
            case .name: "title"
            case .done: "checkbox"
            case .due: "date"
            case .kind: "select"
            case .owner, .meeting, .source: "rich_text"
            }
        }
    }

    /// Includes absent and incorrectly typed properties in a stable order.
    public static func invalidProperties(in schema: Data) throws -> [String] {
        struct Schema: Decodable {
            struct Property: Decodable { let type: String? }
            let properties: [String: Property]
        }
        let fields = try JSONDecoder().decode(Schema.self, from: schema).properties
        return Field.allCases.filter { fields[$0.rawValue]?.type != $0.type }.map(\.rawValue)
    }

    private struct Text: Encodable, Sendable {
        let type = "text"
        let text: [String: String]

        static func parts(_ value: String?) -> [Text] {
            guard let value, !value.isEmpty else { return [] }
            // Respect the per-object content limit without splitting Hindi graphemes.
            var result = [Text]()
            var part = ""
            for character in value {
                if !part.isEmpty && part.utf16.count + character.utf16.count > 2_000 {
                    result.append(Text(text: ["content": part]))
                    part = ""
                }
                part.append(character)
            }
            result.append(Text(text: ["content": part]))
            return result
        }
    }

    private enum Property: Encodable, Sendable {
        case title(String), richText(String?), checkbox(Bool), select(String), date([String: String]?)

        func encode(to encoder: Encoder) throws {
            enum Key: String, CodingKey { case title, rich_text, checkbox, select, date }
            var fields = encoder.container(keyedBy: Key.self)
            switch self {
            case .title(let text): try fields.encode(Text.parts(text), forKey: .title)
            case .richText(let text): try fields.encode(Text.parts(text), forKey: .rich_text)
            case .checkbox(let done): try fields.encode(done, forKey: .checkbox)
            case .select(let name): try fields.encode(["name": name], forKey: .select)
            case .date(let date): try fields.encode(date, forKey: .date) // null clears a previous date.
            }
        }
    }

    private let parent: [String: String]?
    private let properties: [String: Property]?
    private let in_trash: Bool?

    public static func create(item: ActionItem, dataSourceID: String,
                              timeZone: TimeZone = .current) -> Self {
        Self(parent: ["data_source_id": dataSourceID],
             properties: values(item, timeZone: timeZone), in_trash: nil)
    }

    public static func update(item: ActionItem, timeZone: TimeZone = .current) -> Self {
        Self(parent: nil, properties: values(item, timeZone: timeZone), in_trash: nil)
    }

    /// PATCH for deletion on Notion-Version 2026-12-01.
    public static let archive = Self(parent: nil, properties: nil, in_trash: true)

    private static func values(_ item: ActionItem, timeZone: TimeZone) -> [String: Property] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let meeting = item.meetingTitle + " · " + formatter.string(from: item.meetingDate)
        let due = item.dueDate.map { date -> [String: String] in
            guard item.dueHasTime else { return ["start": formatter.string(from: date)] }
            // A numeric offset preserves the instant even in a repeated DST hour.
            formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ssXXXXX"
            return ["start": formatter.string(from: date)]
        }
        let values: [Field: Property] = [
            .name: .title(item.text), .done: .checkbox(item.done), .due: .date(due),
            .owner: .richText(item.owner), .meeting: .richText(meeting),
            .kind: .select(item.kind.rawValue), .source: .richText("Meeting app")
        ]
        return Dictionary(uniqueKeysWithValues: values.map { ($0.key.rawValue, $0.value) })
    }
}
