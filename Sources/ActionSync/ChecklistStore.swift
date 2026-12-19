import Foundation

/// Use one actor per file. Mutations replace the whole snapshot before publishing
/// any changes. The callback runs synchronously in commit order and can feed an
/// AsyncStream for the outbox. Receipts never trigger another upload.
public actor ChecklistStore {
    public enum StoreError: Error { case inactiveItem, blankText, informationalDecision, unknownMeeting }

    public struct Change: Sendable {
        public let item: ActionItem
        /// Current opt-ins. An empty set means local only. Cancel pending writes
        /// for disabled destinations and for items that become review-blocked.
        public let destinations: Set<ActionDestinationKind>
        public var operation: OutboxOperation? {
            if destinations.isEmpty || item.kind == .decision { return nil }
            if item.deletedAt != nil || item.superseded { return .delete }
            return item.needsReview ? nil : .upsert
        }
    }

    private struct Meeting: Codable {
        var revision: Int
        var zone: TimeZone?
        var destinations: Set<ActionDestinationKind> = []
        var deletedAt: Date?
    }
    private struct State: Codable {
        var meetings: [String: Meeting] = [:]
        var items: [String: ActionItem] = [:]
    }
    private let fileURL: URL
    private let onChange: @Sendable (Change) -> Void
    private var state: State

    public init(fileURL: URL = URL.applicationSupportDirectory.appendingPathComponent("ActionSync/checklist.json"),
                onChange: @escaping @Sendable (Change) -> Void = { _ in }) throws {
        self.fileURL = fileURL
        self.onChange = onChange
        do {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            state = State()
        }
    }

    private func commit(_ next: State, changed: [ActionItem]) throws {
        let data = try JSONEncoder().encode(next)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: fileURL, options: .atomic)
        state = next
        for item in changed {
            onChange(Change(item: item, destinations: destinations(for: item.meetingID)))
        }
    }

    /// Replaying an ID leaves all local state intact. A tombstoned meeting is
    /// never restored by a later scan, even when its source file still exists.
    public func upsert(_ summary: ChecklistImport, now: Date = Date()) throws {
        let id = summary.meetingID
        let revision = summary.summaryRevision
        var meeting = state.meetings[id] ?? Meeting(revision: revision, zone: summary.timeZone)
        guard meeting.deletedAt == nil, revision >= meeting.revision else { return }
        var next = state
        var changed: [ActionItem] = []
        if revision > meeting.revision {
            for var item in activeItems(for: id) {
                item.superseded = true
                item.updatedAt = now
                next.items[item.id] = item
                changed.append(item)
            }
            meeting.revision = revision
            meeting.zone = summary.timeZone
        }
        next.meetings[id] = meeting
        for item in summary.items where next.items[item.id] == nil {
            next.items[item.id] = item
            changed.append(item)
        }
        if !changed.isEmpty || state.meetings[id]?.revision != revision {
            try commit(next, changed: changed)
        }
    }

    /// Newest meetings first. Include inactive rows only for history and sync.
    public func list(includeInactive: Bool = false) -> [ActionItem] {
        state.items.values.filter { includeInactive || (!$0.superseded && $0.deletedAt == nil) }
            .sorted { a, b in
                if a.meetingDate != b.meetingDate { return a.meetingDate > b.meetingDate }
                return a.id < b.id
            }
    }

    public func byMeeting() -> [String: [ActionItem]] {
        Dictionary(grouping: list(), by: \.meetingID)
    }

    /// Local calendar dates in the original meetings' zones, with nil for
    /// undated items. Time zone is omitted from the key so equal days group.
    public func byDueDate() -> [DateComponents?: [ActionItem]] {
        let sorted = list().sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
        return Dictionary(grouping: sorted) { item in
            guard let date = item.dueDate, let zone = state.meetings[item.meetingID]?.zone else { return nil }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = zone
            // Calendar may also set isLeapMonth=false. On some Foundation
            // versions that hashes differently from a plain year/month/day.
            let day = cal.dateComponents([.year, .month, .day], from: date)
            return DateComponents(year: day.year, month: day.month, day: day.day)
        }
    }

    private func activeItems(for meetingID: String) -> [ActionItem] {
        list().filter { $0.meetingID == meetingID }
    }

    private func update(_ id: String, now: Date, edit: (inout ActionItem) throws -> Void) throws {
        guard var item = state.items[id], item.deletedAt == nil, !item.superseded else {
            throw StoreError.inactiveItem
        }
        try edit(&item)
        guard item != state.items[id] else { return }
        item.updatedAt = now
        var next = state
        next.items[id] = item
        try commit(next, changed: [item])
    }

    public func toggleDone(id: String, now: Date = Date()) throws {
        try update(id, now: now) {
            guard $0.kind != .decision else { throw StoreError.informationalDecision }
            $0.done.toggle()
        }
    }

    /// Supply the complete edited fields. Nil removes an owner or deadline.
    /// Editing never implicitly confirms a review flag.
    public func edit(id: String, text: String, owner: String?, dueText: String?, now: Date = Date()) throws {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw StoreError.blankText }
        try update(id, now: now) { item in
            item.text = text
            let name = owner?.trimmingCharacters(in: .whitespacesAndNewlines)
            item.owner = name?.isEmpty == false ? name : nil
            if item.dueText != dueText {
                let due = DuePolicy.parse(dueText, meetingDate: item.meetingDate, timeZone: state.meetings[item.meetingID]?.zone)
                item.dueText = dueText
                item.dueDate = due.dueDate
                item.dueHasTime = due.dueHasTime
                item.needsReview = item.needsReview || due.needsReview
            }
        }
    }

    public func confirmReview(id: String, now: Date = Date()) throws {
        try update(id, now: now) { $0.needsReview = false }
    }

    public func deleteMeeting(_ meetingID: String, now: Date = Date()) throws {
        guard var meeting = state.meetings[meetingID], meeting.deletedAt == nil else { return }
        var next = state
        meeting.deletedAt = now
        next.meetings[meetingID] = meeting
        var changed: [ActionItem] = []
        for var item in list(includeInactive: true) where item.meetingID == meetingID && item.deletedAt == nil {
            item.deletedAt = now
            item.updatedAt = now
            next.items[item.id] = item
            changed.append(item)
        }
        try commit(next, changed: changed)
    }

    public func destinations(for meetingID: String) -> Set<ActionDestinationKind> {
        state.meetings[meetingID]?.destinations ?? []
    }

    /// All destinations start disabled. Notify the outbox for existing items
    /// as well as future edits so toggling on after an offline import works.
    public func setDestination(_ kind: ActionDestinationKind, enabled: Bool, for meetingID: String) throws {
        guard var meeting = state.meetings[meetingID], meeting.deletedAt == nil else {
            throw StoreError.unknownMeeting
        }
        guard meeting.destinations.contains(kind) != enabled else { return }
        if enabled { meeting.destinations.insert(kind) }
        else { meeting.destinations.remove(kind) }
        var next = state
        next.meetings[meetingID] = meeting
        try commit(next, changed: activeItems(for: meetingID))
    }

    /// Preserve remote IDs even when a delivery completes after a local edit.
    /// A receipt alone does not prove the latest edit has been delivered.
    public func recordReceipt(_ receipt: String?, for id: String, destination: ActionDestinationKind) throws {
        guard var item = state.items[id] else { throw StoreError.inactiveItem }
        guard item.receipts[destination] != receipt else { return }
        item.receipts[destination] = receipt
        var next = state
        next.items[id] = item
        try commit(next, changed: [])
    }
}
