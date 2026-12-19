// COMPILE-UNVERIFIED — requires the iOS SDK and a signed app on device.
#if os(iOS)
import Foundation
@preconcurrency import BackgroundTasks
import ActionSync

/// Add the identifier to BGTaskSchedulerPermittedIdentifiers and "fetch" to
/// UIBackgroundModes in Info.plist. Register once before app launch completes.
/// Schedule on background entry. iOS controls the actual launch time.
public final class BackgroundFlush: Sendable {
    private let identifier: String
    private let worker: OutboxWorker
    private let interval: TimeInterval

    public init(identifier: String, worker: OutboxWorker, interval: TimeInterval = 900) {
        self.identifier = identifier
        self.worker = worker
        self.interval = interval
    }

    public func register() -> Bool {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { [self] task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handle(refresh)
        }
    }

    public func schedule() throws {
        let request = BGAppRefreshTaskRequest(identifier: identifier)
        request.earliestBeginDate = Date().addingTimeInterval(interval)
        try BGTaskScheduler.shared.submit(request)
    }

    public func cancelPending() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    private func handle(_ task: BGAppRefreshTask) {
        let completion = Completion(task)
        let work = Task {
            let summary = await worker.flush()
            completion.finish(!summary.storageError && !summary.cancelled && !summary.alreadyFlushing &&
                              summary.failed == 0 && summary.retried == 0)
        }
        task.expirationHandler = {
            work.cancel()
            completion.finish(false)
        }
        // Scheduling the next opportunity is independent of this delivery.
        try? schedule()
    }

    /// Expiration and the async result may race. Only the first can complete.
    private final class Completion: @unchecked Sendable {
        private let lock = NSLock()
        private var task: BGAppRefreshTask?

        init(_ task: BGAppRefreshTask) { self.task = task }

        func finish(_ success: Bool) {
            let current = lock.withLock {
                defer { task = nil }
                return task
            }
            current?.setTaskCompleted(success: success)
        }
    }
}
#endif
