// COMPILE-UNVERIFIED — requires the iOS SDK and real path transitions.
#if os(iOS)
import Foundation
import Network
import ActionSync

/// Retain while signed in. Create a new monitor after cancelling.
/// Run a foreground flush after edits as well, including local EventKit work.
public final class ConnectivityMonitor {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "ActionSync.path")

    public init(worker: OutboxWorker) {
        let observer = Observer(worker: worker)
        monitor.pathUpdateHandler = { path in
            observer.update(path.status == .satisfied)
        }
    }

    public func start() { monitor.start(queue: queue) }
    public func cancel() { monitor.cancel() }
    deinit { monitor.cancel() }

    // NWPathMonitor serializes callbacks on the supplied queue.
    private final class Observer: @unchecked Sendable {
        let worker: OutboxWorker
        var connected = false

        init(worker: OutboxWorker) { self.worker = worker }

        func update(_ satisfied: Bool) {
            defer { connected = satisfied }
            guard satisfied, !connected else { return }
            Task { [worker] in await worker.flush() }
        }
    }
}
#endif
