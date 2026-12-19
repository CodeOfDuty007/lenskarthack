import Foundation

public extension ActionItem {
    /// Local ordering and idempotency keys use UTC microseconds. AWS stores
    /// millisecond versions, so advance updatedAt by at least 1 ms per edit.
    var syncVersion: Int64 {
        let micros = (updatedAt.timeIntervalSince1970 * 1_000_000).rounded()
        return Int64(exactly: micros) ?? 0
    }

    var idempotencyKey: String { "\(id):\(syncVersion)" }
}

/// One writer per account-scoped local file. A mutation becomes visible only
/// after the atomic replacement succeeds. Never reset a damaged file silently.
public actor Outbox {
    public enum StorageError: Error { case invalidFile, exhaustedIDs, invalidVersion }

    private struct Key: Codable, Hashable {
        let meetingID: String
        let itemID: String
        let destination: ActionDestinationKind

        init(_ item: ActionItem, _ destination: ActionDestinationKind) {
            meetingID = item.meetingID
            itemID = item.id
            self.destination = destination
        }
    }

    // Keep only version and receipt metadata when a mutation leaves the queue.
    private struct Record: Codable {
        var version: Int64
        var operation: OutboxOperation
        var receipt: String?
        var blocked: Bool
    }

    private struct State: Codable {
        var lastID: Int64 = 0
        var entries: [OutboxEntry] = []
        var records: [Key: Record] = [:]
        // A server throttle applies even if its original item was replaced.
        var throttledUntil: [ActionDestinationKind: Date] = [:]
    }

    private let fileURL: URL
    private var state: State
    private let clock: @Sendable () -> Date
    private let jitter: @Sendable () -> Double
    private var flushing = false

    public init(fileURL: URL, clock: @escaping @Sendable () -> Date = { Date() },
                jitter: @escaping @Sendable () -> Double = { Double.random(in: 0...1) }) throws {
        guard fileURL.isFileURL, fileURL.host?.isEmpty != false else { throw StorageError.invalidFile }
        self.fileURL = fileURL
        self.clock = clock
        self.jitter = jitter
        if FileManager.default.fileExists(atPath: fileURL.path) {
            let decoded = try JSONDecoder().decode(State.self, from: Data(contentsOf: fileURL))
            var previous: Int64 = 0
            guard decoded.lastID >= 0 else { throw StorageError.invalidFile }
            for entry in decoded.entries {
                guard entry.id > previous, entry.id <= decoded.lastID, entry.attempts >= 0,
                      entry.operation == .delete || Self.eligible(entry.item),
                      let record = decoded.records[Key(entry.item, entry.destination)],
                      !record.blocked, record.version == entry.item.syncVersion,
                      record.operation == entry.operation else { throw StorageError.invalidFile }
                previous = entry.id
            }
            state = decoded
        } else {
            state = State()
        }
    }

    private func save(_ next: State) throws {
        let bytes = try JSONEncoder().encode(next)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try bytes.write(to: fileURL, options: .atomic)
        state = next
    }

    private static func eligible(_ item: ActionItem) -> Bool {
        !item.needsReview && !item.superseded && item.deletedAt == nil
    }

    /// A newly blocked edit also withdraws an older queued upsert. An equally
    /// dated delete wins over an upsert. Fresh mutations get fresh queue IDs.
    @discardableResult
    public func enqueue(item: ActionItem, operation: OutboxOperation,
                        destinations: [ActionDestinationKind], now: Date? = nil) throws -> [OutboxEntry] {
        guard Int64(exactly: (item.updatedAt.timeIntervalSince1970 * 1_000_000).rounded()) != nil else { throw StorageError.invalidVersion }
        var next = state
        let date = now ?? clock()
        var added: [OutboxEntry] = []
        var changed = false
        for destination in destinations {
            let key = Key(item, destination)
            let old = next.records[key]
            let blocked = operation == .upsert && !Self.eligible(item)
            if let old {
                guard old.version <= item.syncVersion else { continue }
                if old.version == item.syncVersion {
                    if old.operation == .delete || (operation == .upsert && blocked == old.blocked) { continue }
                }
                if blocked && old.operation == .delete { continue }
            }
            changed = true
            let receipt = old?.receipt ?? item.receipts[destination]
            next.records[key] = Record(version: item.syncVersion, operation: operation,
                                       receipt: receipt, blocked: blocked)
            next.entries.removeAll { Key($0.item, $0.destination) == key }
            if blocked { continue }
            guard next.lastID < Int64.max else { throw StorageError.exhaustedIDs }
            next.lastID += 1
            var snapshot = item
            // Evidence belongs to the local checklist. Adapters only need
            // their own receipt, and a delete has no use for action content.
            snapshot.evidence = []
            snapshot.receipts = [:]
            snapshot.receipts[destination] = receipt
            if operation == .delete {
                snapshot.text = ""
                snapshot.meetingTitle = ""
                snapshot.owner = nil
                snapshot.dueText = nil
                snapshot.dueDate = nil
            }
            let entry = OutboxEntry(id: next.lastID, destination: destination,
                                    operation: operation, item: snapshot,
                                    nextAttemptAt: max(date, next.throttledUntil[destination] ?? date))
            next.entries.append(entry)
            added.append(entry)
        }
        if changed { try save(next) }
        return added
    }

    public func pending() -> [OutboxEntry] { state.entries.filter { !$0.failedPermanently } }
    public func failed() -> [OutboxEntry] { state.entries.filter(\.failedPermanently) }

    public func receipt(for item: ActionItem, destination: ActionDestinationKind) -> String? {
        state.records[Key(item, destination)]?.receipt
    }

    public func markDelivered(id: Int64, receipt: String?) throws {
        guard let entry = state.entries.first(where: { $0.id == id }) else { return }
        try acknowledge(entry, receipt: receipt)
    }

    // A replacement may arrive during network I/O. Preserve the returned
    // remote ID for the successor without acknowledging the newer mutation.
    func acknowledge(_ entry: OutboxEntry, receipt: String?) throws {
        var next = state
        let key = Key(entry.item, entry.destination)
        next.entries.removeAll { $0.id == entry.id }
        if receipt != nil || entry.operation == .delete {
            next.records[key]?.receipt = receipt
            if let index = next.entries.firstIndex(where: { Key($0.item, $0.destination) == key }) {
                next.entries[index].item.receipts[entry.destination] = receipt
            }
        }
        try save(next)
    }

    /// Exponential delay, 1–2 s initially, capped at one hour. A larger
    /// Retry-After always wins. Inject a 0...1 jitter source for tests.
    public func markRetry(id: Int64, after: TimeInterval? = nil, reason: String,
                          now: Date? = nil) throws {
        guard let entry = current(id) else { return }
        try retry(entry, after: after, reason: reason, now: now ?? clock())
    }

    func retry(_ entry: OutboxEntry, after: TimeInterval?, reason: String, now: Date) throws {
        var next = state
        if let after, after.isFinite, after > 0 {
            let until = now.addingTimeInterval(after)
            let kind = entry.destination
            next.throttledUntil[kind] = max(next.throttledUntil[kind] ?? until, until)
            for index in next.entries.indices where next.entries[index].destination == kind {
                next.entries[index].nextAttemptAt = max(next.entries[index].nextAttemptAt, until)
            }
        }
        if let index = next.entries.firstIndex(where: { $0.id == entry.id && !$0.failedPermanently }) {
            let attempts = next.entries[index].attempts
            let base = Double(1 << min(12, attempts))
            let local = min(3600, base * (1 + min(1, max(0, jitter()))))
            next.entries[index].attempts = attempts == Int.max ? attempts : attempts + 1
            next.entries[index].nextAttemptAt = max(next.entries[index].nextAttemptAt, now.addingTimeInterval(local))
            next.entries[index].lastError = reason
        }
        try save(next)
    }

    public func markFailed(id: Int64, reason: String) throws {
        guard let index = state.entries.firstIndex(where: { $0.id == id }) else { return }
        var next = state
        next.entries[index].failedPermanently = true
        next.entries[index].lastError = reason
        try save(next)
    }

    // Actors are reentrant. Share the lease even across multiple workers
    // attached to this outbox, including background and foreground triggers.
    func beginFlush() -> [OutboxEntry]? {
        guard !flushing else { return nil }
        flushing = true
        return pending()
    }

    func current(_ id: Int64) -> OutboxEntry? {
        state.entries.first { $0.id == id && !$0.failedPermanently }
    }

    func endFlush() { flushing = false }
}
