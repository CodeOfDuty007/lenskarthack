// ActionSync core types (orchestrator-authored contract for C1, C2, C3; owner afterwards: C2 for
// ActionItem, C1 for outbox types). Foundation-only so it builds and tests on macOS and iOS.
// Privacy rule: nothing here may carry transcript text, audio, voice embeddings or speaker IDs.
import Foundation

public enum ActionKind: String, Codable, Sendable, CaseIterable { case task, open, decision }

/// Where a checklist item can be sent. EventKit writes locally (works offline); the others need network.
public enum ActionDestinationKind: String, Codable, Sendable, CaseIterable { case eventKit, notion, aws }

/// One checklist item derived from teammate B's saved meeting summary.
public struct ActionItem: Codable, Sendable, Equatable, Identifiable {
    /// Stable: meetingID + summaryRevision + entry index + text hash. Re-import never duplicates.
    public var id: String
    public var meetingID: String
    public var meetingTitle: String
    public var meetingDate: Date
    public var summaryRevision: Int
    public var kind: ActionKind
    public var text: String
    public var owner: String?
    /// Due wording exactly as spoken ("Monday tak", "Thursday 10 am").
    public var dueText: String?
    /// Parsed only when unambiguous; otherwise nil.
    public var dueDate: Date?
    /// True when the time of day is explicit (then a calendar event may be created).
    public var dueHasTime: Bool
    /// From B's `review` / `dateNeedsReview`, or set when parsing is ambiguous. Never pushed while true.
    public var needsReview: Bool
    /// Evidence references (B's cited row indices / turn IDs) for tap-through; never sent off device.
    public var evidence: [String]
    public var done: Bool
    public var superseded: Bool
    public var updatedAt: Date
    public var deletedAt: Date?
    /// Per-destination receipts (EventKit calendarItemIdentifier, Notion page ID, AWS version).
    public var receipts: [ActionDestinationKind: String]

    public init(id: String, meetingID: String, meetingTitle: String, meetingDate: Date, summaryRevision: Int,
                kind: ActionKind, text: String, owner: String? = nil, dueText: String? = nil, dueDate: Date? = nil,
                dueHasTime: Bool = false, needsReview: Bool = false, evidence: [String] = [], done: Bool = false,
                superseded: Bool = false, updatedAt: Date, deletedAt: Date? = nil,
                receipts: [ActionDestinationKind: String] = [:]) {
        self.id = id; self.meetingID = meetingID; self.meetingTitle = meetingTitle; self.meetingDate = meetingDate
        self.summaryRevision = summaryRevision; self.kind = kind; self.text = text; self.owner = owner
        self.dueText = dueText; self.dueDate = dueDate; self.dueHasTime = dueHasTime; self.needsReview = needsReview
        self.evidence = evidence; self.done = done; self.superseded = superseded; self.updatedAt = updatedAt
        self.deletedAt = deletedAt; self.receipts = receipts
    }
}

public enum OutboxOperation: String, Codable, Sendable { case upsert, delete }

/// Pending mutation (AWS-recommended offline pattern): ordered, retried until delivered or failed.
public struct OutboxEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: Int64
    public var destination: ActionDestinationKind
    public var operation: OutboxOperation
    public var item: ActionItem
    public var attempts: Int
    public var nextAttemptAt: Date
    public var lastError: String?
    public var failedPermanently: Bool
    public init(id: Int64, destination: ActionDestinationKind, operation: OutboxOperation, item: ActionItem,
                attempts: Int = 0, nextAttemptAt: Date, lastError: String? = nil, failedPermanently: Bool = false) {
        self.id = id; self.destination = destination; self.operation = operation; self.item = item
        self.attempts = attempts; self.nextAttemptAt = nextAttemptAt; self.lastError = lastError
        self.failedPermanently = failedPermanently
    }
}

public enum DeliveryResult: Sendable, Equatable {
    /// Delivered; receipt is the remote identifier/version to store on the item.
    case delivered(receipt: String?)
    /// Transient (offline, 5xx, 429): retry later, optionally after a server-suggested delay.
    case retry(after: TimeInterval?, reason: String)
    /// Permanent (4xx other than 429, schema mismatch, missing credentials): stop and show the user.
    case failed(reason: String)
}

/// A place checklist items are sent. Implementations: EventKit (iOS), Notion (REST), AWS (HTTP API), fakes in tests.
public protocol ActionDestination: Sendable {
    var kind: ActionDestinationKind { get }
    func deliver(_ operation: OutboxOperation, item: ActionItem) async -> DeliveryResult
}
