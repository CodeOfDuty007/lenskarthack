import Foundation

public actor OutboxWorker {
    public struct Summary: Sendable, Equatable {
        public fileprivate(set) var delivered = 0
        public fileprivate(set) var retried = 0
        public fileprivate(set) var failed = 0
        public fileprivate(set) var pending = 0
        public fileprivate(set) var alreadyFlushing = false
        public fileprivate(set) var storageError = false
        public fileprivate(set) var cancelled = false
    }

    private let outbox: Outbox
    private let destinations: [ActionDestinationKind: any ActionDestination]
    private let clock: @Sendable () -> Date

    public init(outbox: Outbox, destinations: [any ActionDestination],
                clock: @escaping @Sendable () -> Date = { Date() }) {
        self.outbox = outbox
        self.destinations = Dictionary(destinations.map { ($0.kind, $0) }, uniquingKeysWith: { first, _ in first })
        self.clock = clock
    }

    /// Process a bounded snapshot. A delayed head blocks only its destination.
    /// A permanent failure is parked for inspection and never auto-retried.
    /// Each adapter can derive item.idempotencyKey from the unchanged snapshot.
    @discardableResult
    public func flush(now: Date? = nil) async -> Summary {
        var summary = Summary()
        guard let batch = await outbox.beginFlush() else {
            summary.alreadyFlushing = true
            summary.pending = await outbox.pending().count
            return summary
        }
        var stopped = Set<ActionDestinationKind>()
        for candidate in batch {
            if Task.isCancelled { break }
            let kind = candidate.destination
            guard !stopped.contains(kind), let destination = destinations[kind],
                  let entry = await outbox.current(candidate.id) else { continue }
            guard entry.nextAttemptAt <= (now ?? clock()) else {
                stopped.insert(kind)
                continue
            }
            let result = await destination.deliver(entry.operation, item: entry.item)
            do {
                switch result {
                case .delivered(let receipt):
                    try await outbox.acknowledge(entry, receipt: receipt)
                    summary.delivered += 1
                case .retry(let delay, let reason):
                    try await outbox.retry(entry, after: delay, reason: reason, now: now ?? clock())
                    summary.retried += 1
                    stopped.insert(kind)
                case .failed(let reason):
                    try await outbox.markFailed(id: entry.id, reason: reason)
                    summary.failed += 1
                    stopped.insert(kind)
                }
            } catch {
                // Persistence failed. Leave the entry for an idempotent replay.
                summary.storageError = true
                break
            }
        }
        summary.cancelled = Task.isCancelled
        summary.pending = await outbox.pending().count
        await outbox.endFlush()
        return summary
    }
}
