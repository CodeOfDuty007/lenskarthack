import MeetingContract

/// One deterministic test take. The final script may include delayed input
/// from other meetings. A missing valid terminal becomes an explicit failure.
public actor ScriptedSpeechSession: SpeechSession {
    public nonisolated let events: AsyncStream<SpeechEvent>
    private let output: AsyncStream<SpeechEvent>.Continuation
    private var snapshots: [LiveSnapshot]
    private var afterStop: [SpeechEvent]
    private var active: MeetingID?
    private var finished = false

    public init(snapshots: [LiveSnapshot] = [], afterStop: [SpeechEvent]) {
        (events, output) = AsyncStream.makeStream()
        self.snapshots = snapshots
        self.afterStop = afterStop
    }

    public func readiness() -> SpeechReadiness { .ready }

    public func start(_ request: SessionStart) throws {
        guard active == nil, !finished else { throw SpeechFailure.duplicateStart }
        active = request.meetingID
        var previous: Int?
        for snapshot in snapshots where snapshot.meetingID == active {
            guard previous.map({ snapshot.sequence > $0 }) ?? true else { continue }
            output.yield(.snapshot(snapshot))
            previous = snapshot.sequence
        }
        snapshots = []
    }

    public func requestStop() {
        guard let active else { return }
        for event in afterStop where event.meetingID == active {
            switch event {
            case .snapshot: continue
            case .progress: output.yield(event)
            case .terminal(_, let outcome):
                switch outcome {
                case .complete(let result), .partial(let result, _), .failed(_, let result?):
                    guard result.meetingID == active, result.revision == 1 else { continue }
                case .cancelled, .failed(_, nil): break
                }
                finish(outcome)
                return
            }
        }
        finish(.failed(.recognitionFailed, partial: nil))
    }

    public func cancel() { finish(.cancelled) }

    public func cleanup(_ meetingID: MeetingID) {
        if active == meetingID { cancel() }
    }

    private func finish(_ outcome: TerminalOutcome) {
        guard let active else { return }
        finished = true
        self.active = nil
        afterStop = []
        output.yield(.terminal(meetingID: active, outcome: outcome))
        output.finish()
    }
}
