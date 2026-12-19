import Foundation
import Testing
import ActionSync

private let epoch = Date(timeIntervalSince1970: 0)

private func sample(_ id: String, _ time: Double = 0) -> ActionItem {
    ActionItem(id: id, meetingID: "fiction", meetingTitle: "Practice", meetingDate: epoch,
               summaryRevision: 1, kind: .task, text: "Pack the samples",
               updatedAt: epoch.addingTimeInterval(time))
}

private actor Sink: ActionDestination {
    nonisolated let kind: ActionDestinationKind
    var results: [DeliveryResult]
    private(set) var keys: [String] = []
    private(set) var operations: [OutboxOperation] = []
    private(set) var receipts: [String?] = []

    init(_ kind: ActionDestinationKind, _ results: [DeliveryResult] = []) {
        self.kind = kind
        self.results = results
    }

    func deliver(_ operation: OutboxOperation, item: ActionItem) async -> DeliveryResult {
        keys.append(item.idempotencyKey)
        operations.append(operation)
        receipts.append(item.receipts[kind])
        return results.isEmpty ? .delivered(receipt: "ok") : results.removeFirst()
    }
}

private final class Fixture: Sendable {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    func open() throws -> Outbox { try Outbox(fileURL: file, clock: { epoch }, jitter: { 0.5 }) }
    deinit { try? FileManager.default.removeItem(at: file) }
}

@Suite struct C1OutboxTests {
    @Test func coalescePerDestinationAndRejectStaleReplays() async throws {
        let f = Fixture()
        let box = try f.open()
        try await box.enqueue(item: sample("a"), operation: .upsert, destinations: [.aws, .notion, .aws])
        try await box.enqueue(item: sample("b"), operation: .upsert, destinations: [.aws])
        try await box.enqueue(item: sample("a", 2), operation: .upsert, destinations: [.aws])
        try await box.enqueue(item: sample("a", 1), operation: .upsert, destinations: [.aws])
        let entries = await box.pending()
        #expect(entries.map(\.id) == [2, 3, 4])
        #expect(entries.map(\.destination) == [.notion, .aws, .aws])
        #expect(entries.map(\.item.idempotencyKey) == ["a:0", "b:0", "a:2000000"])
        #expect(try await f.open().pending() == entries)
    }

    @Test func reviewAndSupersededWithdrawPendingButAllowDeletes() async throws {
        let f = Fixture()
        let box = try f.open()
        var review = sample("a", 2)
        review.needsReview = true
        var superseded = sample("b", 2)
        superseded.superseded = true
        for item in [review, superseded] {
            try await box.enqueue(item: sample(item.id), operation: .upsert, destinations: [.aws])
            try await box.enqueue(item: item, operation: .upsert, destinations: [.aws, .notion])
            try await box.enqueue(item: sample(item.id), operation: .upsert, destinations: [.aws])
        }
        #expect(await box.pending().isEmpty)
        for item in [review, superseded] {
            try await box.enqueue(item: item, operation: .delete, destinations: [.aws])
        }
        let sink = Sink(.aws)
        let worker = OutboxWorker(outbox: box, destinations: [sink], clock: { epoch })
        #expect(await worker.flush().delivered == 2)
        #expect(await sink.operations == [.delete, .delete])
    }

    @Test func offlineBackoffOrderingAndServerDelaySurviveReload() async throws {
        let f = Fixture()
        let box = try f.open()
        for id in ["a","b"] {
            try await box.enqueue(item: sample(id), operation: .upsert, destinations: [.aws, .eventKit])
        }
        let aws = Sink(.aws, [.retry(after: nil, reason: "offline"), .retry(after: nil, reason: "500"),
                              .retry(after: 90, reason: "429"), .delivered(receipt: "v1")])
        let local = Sink(.eventKit)
        let first = await OutboxWorker(outbox: box, destinations: [aws, local], clock: { epoch }).flush()
        #expect(first.delivered == 2 && first.retried == 1 && first.pending == 2)
        #expect(await local.keys == ["a:0", "b:0"])
        let restored = try f.open()
        let worker = OutboxWorker(outbox: restored, destinations: [aws])
        #expect(await restored.pending().first?.nextAttemptAt == epoch.addingTimeInterval(1.5))
        #expect(await worker.flush(now: epoch.addingTimeInterval(1)).delivered == 0)
        #expect(await aws.keys == ["a:0"])
        #expect(await worker.flush(now: epoch.addingTimeInterval(1.5)).retried == 1)
        #expect(await restored.pending().first?.nextAttemptAt == epoch.addingTimeInterval(4.5))
        #expect(await worker.flush(now: epoch.addingTimeInterval(4.5)).retried == 1)
        let head = try #require(await restored.pending().first)
        #expect(head.nextAttemptAt == epoch.addingTimeInterval(94.5))
        #expect(head.attempts == 3 && head.lastError == "429")
        #expect(await worker.flush(now: epoch.addingTimeInterval(94)).delivered == 0)
        #expect(await worker.flush(now: epoch.addingTimeInterval(94.5)).delivered == 2)
        #expect(await aws.keys == ["a:0", "a:0", "a:0", "a:0", "b:0"])
        let empty = try f.open()
        #expect(await empty.pending().isEmpty)
        #expect(await empty.receipt(for: sample("a"), destination: .aws) == "v1")
        let next = try await empty.enqueue(item: sample("c"), operation: .upsert, destinations: [.aws])
        #expect(next.first?.id == 5)
    }

    @Test func permanent400StopsRetriesButOtherDestinationsContinue() async throws {
        let f = Fixture()
        let box = try f.open()
        try await box.enqueue(item: sample("a"), operation: .upsert, destinations: [.aws, .notion])
        let aws = Sink(.aws, [.failed(reason: "400")])
        let worker = OutboxWorker(outbox: box, destinations: [aws, Sink(.notion)])
        let result = await worker.flush(now: epoch)
        #expect(result.failed == 1 && result.delivered == 1 && result.pending == 0)
        #expect(await worker.flush().delivered == 0)
        let persisted = try await f.open().failed()
        #expect(persisted.count == 1)
        #expect(persisted.first?.lastError == "400")
        #expect(await aws.keys.count == 1)
    }

    @Test func deleteTakesPrecedenceAndUsesPriorReceipt() async throws {
        let f = Fixture()
        let box = try f.open()
        try await box.enqueue(item: sample("a"), operation: .upsert, destinations: [.notion])
        try await box.markDelivered(id: 1, receipt: "page")
        try await box.enqueue(item: sample("a", 1), operation: .upsert, destinations: [.notion])
        try await box.enqueue(item: sample("a", 1), operation: .delete, destinations: [.notion])
        try await box.enqueue(item: sample("a", 1), operation: .upsert, destinations: [.notion])
        let sink = Sink(.notion, [.delivered(receipt: nil)])
        let worker = OutboxWorker(outbox: box, destinations: [sink])
        #expect(await worker.flush().delivered == 1)
        #expect(await sink.operations == [.delete])
        #expect(await sink.receipts == ["page"])
        #expect(await box.receipt(for: sample("a"), destination: .notion) == nil)
    }

    @Test func corruptOrUnwritableFileNeverResetsIDs() async throws {
        let f = Fixture()
        let box = try f.open()
        try FileManager.default.createDirectory(at: f.file, withIntermediateDirectories: false)
        await #expect(throws: (any Error).self) {
            try await box.enqueue(item: sample("a"), operation: .upsert, destinations: [.aws])
        }
        #expect(await box.pending().isEmpty)
        try FileManager.default.removeItem(at: f.file)
        try Data("broken".utf8).write(to: f.file)
        #expect(throws: (any Error).self) { try f.open() }
    }

    @Test func replacementDuringFlushRetainsReceiptAndSkipsWithdrawnItem() async throws {
        let f = Fixture()
        let box = try f.open()
        for id in ["a","b"] {
            try await box.enqueue(item: sample(id), operation: .upsert, destinations: [.notion])
        }
        let gate = PausedDestination()
        let worker = OutboxWorker(outbox: box, destinations: [gate])
        let task = Task { await worker.flush() }
        var iterator = gate.entered.stream.makeAsyncIterator()
        _ = await iterator.next()
        let concurrent = await worker.flush()
        #expect(concurrent.alreadyFlushing)
        var blocked = sample("b", 1)
        blocked.needsReview = true
        try await box.enqueue(item: blocked, operation: .upsert, destinations: [.notion])
        try await box.enqueue(item: sample("a", 1), operation: .delete, destinations: [.notion])
        gate.release.continuation.finish()
        let result = await task.value
        #expect(result.delivered == 1 && result.pending == 1)
        let remaining = try #require(await box.pending().first)
        #expect(remaining.operation == .delete)
        #expect(remaining.item.receipts[.notion] == "created")
    }
}

private struct PausedDestination: ActionDestination {
    let kind = ActionDestinationKind.notion
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    func deliver(_ operation: OutboxOperation, item: ActionItem) async -> DeliveryResult {
        entered.continuation.yield(())
        for await _ in release.stream {}
        return .delivered(receipt: "created")
    }
}

@Test func C1ServerDelaySurvivesCoalescingAndReload() async throws {
    let f = Fixture()
    let box = try f.open()
    try await box.enqueue(item: sample("a"), operation: .upsert, destinations: [.aws])
    try await box.markRetry(id: 1, after: 7200, reason: "429")
    let reopened = try f.open()
    try await reopened.enqueue(item: sample("a", 10), operation: .upsert, destinations: [.aws])
    try await reopened.enqueue(item: sample("b"), operation: .upsert, destinations: [.aws, .eventKit])
    let cloud = Sink(.aws)
    let worker = OutboxWorker(outbox: reopened, destinations: [cloud, Sink(.eventKit)])
    #expect(await worker.flush(now: epoch.addingTimeInterval(7199)).delivered == 1)
    #expect(await cloud.keys.isEmpty)
    #expect(await worker.flush(now: epoch.addingTimeInterval(7200)).delivered == 2)
}

@Test func C1DeleteSnapshotRetainsOnlyRequiredRoutingInformation() async throws {
    let f = Fixture()
    let box = try f.open()
    var item = sample("a")
    item.owner = "Fiction"
    item.evidence = ["local"]
    item.dueText = "next week"
    item.receipts = [.aws: "version", .notion: "page"]
    try await box.enqueue(item: item, operation: .delete, destinations: [.notion])
    let snapshot = try #require(await box.pending().first?.item)
    #expect(snapshot.id == item.id && snapshot.meetingID == item.meetingID)
    #expect(snapshot.evidence.isEmpty && snapshot.text.isEmpty && snapshot.meetingTitle.isEmpty)
    #expect(snapshot.owner == nil && snapshot.dueText == nil)
    #expect(snapshot.receipts == [.notion: "page"])
}

@Test func C1AWSSharedBatchDeleteAndStaleReplay() async throws {
    let fixture = Fixture()
    let box = try fixture.open()
    var item = ActionItem(id: "m#1#0#x", meetingID: "m", meetingTitle: "Practice", meetingDate: epoch,
                          summaryRevision: 1, kind: .task, text: "Pack samples", owner: "Mira",
                          dueText: "कल", dueDate: epoch.addingTimeInterval(118_800), dueHasTime: true,
                          evidence: ["local-only"], done: true, updatedAt: epoch.addingTimeInterval(0.125))
    let upserts = try await box.enqueue(item: item, operation: .upsert, destinations: [.aws])
    let upsert = try #require(upserts.first)
    item.updatedAt = epoch.addingTimeInterval(0.250)
    let deletes = try await box.enqueue(item: item, operation: .delete, destinations: [.aws])
    let delete = try #require(deletes.first)
    let entries = [upsert, delete, upsert]
    let batch = AWSBatchPayload(items: entries.map { AWSItemPayload(item: $0.item, operation: $0.operation) })
    #expect(batch == AWSBatchPayload(entries: entries))
    let data = try JSONEncoder().encode(batch)
    let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let rows = try #require(root["items"] as? [[String: Any]])
    let required: Set<String> = ["itemId", "meetingId", "meetingTitle", "meetingDate", "kind", "text",
                                 "dueHasTime", "done", "updatedAt", "deleted"]
    #expect(rows.count == 3)
    #expect(rows.compactMap { $0["deleted"] as? Bool } == [false, true, false])
    #expect(rows.compactMap { $0["updatedAt"] as? String } == [
        "1970-01-01T00:00:00.125Z", "1970-01-01T00:00:00.250Z", "1970-01-01T00:00:00.125Z"
    ])
    for row in rows {
        if row["deleted"] as? Bool == true {
            #expect(Set(row.keys) == required)
            #expect(row["text"] as? String == "")
            #expect(row["meetingTitle"] as? String == "")
        } else {
            #expect(Set(row.keys) == required.union(["owner", "dueText", "dueDate"]))
            #expect(row["owner"] as? String == "Mira")
            #expect(row["dueText"] as? String == "कल")
            #expect(row["dueDate"] as? String == "1970-01-02T09:00:00.000Z")
        }
    }
}
