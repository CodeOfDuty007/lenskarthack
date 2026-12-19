import Foundation
import MeetingContract

/// Allocate one engine and event stream per meeting. All capture callbacks
/// carry the original meeting ID, including those in flight during cleanup.
public actor SessionEngine: SpeechSession {
    public enum State: Sendable, Equatable {
        case ready, recording, finalising, terminal
    }

    public typealias Finalizer = @Sendable (CapturedAudio) async -> TerminalOutcome

    public nonisolated let events: AsyncStream<SpeechEvent>
    public private(set) var state: State = .ready
    private let output: AsyncStream<SpeechEvent>.Continuation
    private let availability: SpeechReadiness
    private let nowMS: @Sendable () -> Int
    private var finalizer: Finalizer?
    private var onEmission: (@Sendable (Int) -> Void)?
    private var onTerminal: (@Sendable (TerminalOutcome) -> Void)?

    package func observe(emission: @escaping @Sendable (Int) -> Void,
                         terminal: @escaping @Sendable (TerminalOutcome) -> Void) {
        onEmission = emission
        onTerminal = terminal
    }

    private var work: Task<Void, Never>?
    private var request: SessionStart?
    private var origin = 0
    private var lastPreview: LiveSnapshot?
    private var stopMS: Int?
    private var audio: AudioBufferLedger
    private var interruptions: [Gap] = []

    public init(readiness: SpeechReadiness, sampleRate: Int = 16_000,
                nowMS: @escaping @Sendable () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1_000) },
                finalize: @escaping Finalizer) {
        (events, output) = AsyncStream.makeStream()
        availability = readiness
        self.nowMS = nowMS
        audio = AudioBufferLedger(sampleRate: sampleRate)
        finalizer = finalize
    }

    public func readiness() -> SpeechReadiness { availability }

    public func start(_ request: SessionStart) throws {
        guard state == .ready else { throw SpeechFailure.duplicateStart }
        if case .unavailable(let reason) = availability { throw reason }
        self.request = request
        origin = nowMS()
        state = .recording
    }

    @discardableResult
    public func accept(_ buffer: CaptureBuffer, meetingID: MeetingID) -> Bool {
        guard state == .recording, request?.meetingID == meetingID else { return false }
        return audio.accept(buffer)
    }

    public func publish(_ snapshot: LiveSnapshot) {
        guard state == .recording, request?.meetingID == snapshot.meetingID,
              stopMS == nil, lastPreview.map({ snapshot.sequence > $0.sequence }) ?? true else { return }
        lastPreview = snapshot
        onEmission?(snapshot.sequence)
        output.yield(.snapshot(snapshot))
    }

    /// Close previews before the source flushes its last accepted frames.
    package func beginDrain(_ meetingID: MeetingID) {
        guard state == .recording, request?.meetingID == meetingID, stopMS == nil else { return }
        stopMS = elapsedMS
    }

    package func recordGap(_ gap: Gap, meetingID: MeetingID) {
        guard state == .recording, request?.meetingID == meetingID else { return }
        interruptions.append(gap)
    }

    package func previewUnavailable(_ meetingID: MeetingID) {
        guard state == .recording, request?.meetingID == meetingID, stopMS == nil else { return }
        output.yield(.progress(meetingID: meetingID, stage: "liveRecognitionFailed"))
    }

    /// A missing resume callback leaves the end unknown, even after Stop.
    public func interrupt(_ meetingID: MeetingID) {
        guard state == .recording, request?.meetingID == meetingID,
              interruptions.last?.endMS != nil || interruptions.isEmpty else { return }
        interruptions.append(Gap(startMS: elapsedMS, reason: .interruption))
    }

    public func resume(_ meetingID: MeetingID) {
        guard state == .recording, request?.meetingID == meetingID,
              let gap = interruptions.last, gap.endMS == nil else { return }
        interruptions[interruptions.count - 1] = Gap(startMS: gap.startMS, endMS: elapsedMS,
                                                     reason: .interruption)
    }

    private var elapsedMS: Int { max(0, nowMS() - origin) }

    public func requestStop() {
        guard state == .recording, let request, let finalizer else { return }
        state = .finalising
        let drainedMS = elapsedMS
        let duration = max(stopMS ?? drainedMS, audio.durationMS, interruptions.compactMap(\.endMS).max() ?? 0)
        let buffers = audio.closeAndDrain()
        let gaps = interruptions + audio.gaps.filter { loss in
            !interruptions.contains { $0.startMS == loss.startMS && $0.endMS == loss.endMS }
        }
        let capture = CapturedAudio(originMS: origin, stopMS: stopMS, drainedMS: drainedMS,
                                    lastPreview: lastPreview, request: request, sampleRate: audio.sampleRate,
                                    buffers: buffers, durationMS: duration, gaps: gaps)
        guard !buffers.isEmpty else {
            let empty = transcript(for: capture, gaps: gaps)
            finish(outcome(for: empty))
            return
        }
        output.yield(.progress(meetingID: request.meetingID, stage: "finalising"))
        work = Task {
            guard !Task.isCancelled else { return }
            let result = await finalizer(capture)
            guard state == .finalising else { return }
            finish(normalize(result, for: capture))
        }
    }

    public func cancel() {
        work?.cancel()
        finish(.cancelled)
    }

    public func cleanup(_ meetingID: MeetingID) {
        guard request?.meetingID == meetingID else { return }
        cancel()
    }

    private func finish(_ outcome: TerminalOutcome) {
        guard let request, state == .recording || state == .finalising else { return }
        state = .terminal
        work = nil
        finalizer = nil
        lastPreview = nil
        audio = AudioBufferLedger(sampleRate: audio.sampleRate)
        interruptions = []
        self.request = nil
        onTerminal?(outcome)
        output.yield(.terminal(meetingID: request.meetingID, outcome: outcome))
        output.finish()
    }

    /// Capture metadata is authoritative. A downstream success cannot hide
    /// an interruption, and a failed stage cannot discard usable evidence.
    private func normalize(_ outcome: TerminalOutcome, for capture: CapturedAudio) -> TerminalOutcome {
        let source: OriginalTranscript
        var gaps = capture.gaps
        var requiresGap = false
        var failure: SpeechFailure?
        func failed(_ reason: SpeechFailure) -> TerminalOutcome {
            .failed(reason, partial: capture.gaps.isEmpty ? nil : transcript(for: capture, gaps: capture.gaps))
        }
        switch outcome {
        case .cancelled: return .cancelled
        case .failed(let reason, nil):
            return failed(reason)
        case .failed(let reason, let partial?):
            source = partial
            failure = reason
            let gapReason: GapReason
            switch reason {
            case .attributionFailed, .missingAsset(.embedding), .missingAsset(.segmentation),
                 .invalidAsset(.embedding), .invalidAsset(.segmentation):
                gapReason = .attributionFailed
            case .microphonePermissionRequired, .microphoneDenied, .microphoneUnavailable, .captureFailed:
                gapReason = .inputLost
            case .recognitionFailed, .missingAsset, .invalidAsset:
                gapReason = .recognitionFailed
            case .duplicateStart:
                return failed(reason)
            }
            if !(gaps + source.gaps).contains(where: { $0.reason == gapReason }) {
                gaps.append(Gap(reason: gapReason))
            }
        case .partial(let partial, let reported):
            source = partial
            requiresGap = true
            for gap in reported where !gaps.contains(gap) { gaps.append(gap) }
        case .complete(let complete):
            source = complete
        }
        guard source.meetingID == capture.request.meetingID,
              source.configurationID == capture.request.configurationID, source.revision == 1 else {
            return failed(.recognitionFailed)
        }
        for gap in source.gaps where !gaps.contains(gap) { gaps.append(gap) }
        if (source.status == .partial || requiresGap) && gaps.isEmpty {
            // A partial without a gap has no evidence for its cause or interval.
            return .failed(.recognitionFailed, partial: source)
        }
        let result = transcript(for: capture, source: source, gaps: gaps)
        return self.outcome(for: result, failure: failure)
    }

    private func outcome(for result: OriginalTranscript, failure: SpeechFailure? = nil) -> TerminalOutcome {
        guard !result.gaps.isEmpty else { return .complete(result) }
        if result.words.contains(where: { word in word.text.contains { !$0.isWhitespace } }) {
            return .partial(result, gaps: result.gaps)
        }
        // Keep metadata on the failure when no speech survived.
        let reason: SpeechFailure
        if let failure { reason = failure }
        else if result.gaps.contains(where: { $0.reason == .recognitionFailed }) { reason = .recognitionFailed }
        else if result.gaps.contains(where: { $0.reason == .attributionFailed }) { reason = .attributionFailed }
        else { reason = .captureFailed }
        return .failed(reason, partial: result)
    }

    private func transcript(for capture: CapturedAudio, source: OriginalTranscript? = nil,
                            gaps: [Gap]) -> OriginalTranscript {
        let words = source?.words ?? []
        let turns = source?.turns ?? []
        let empty = words.isEmpty && turns.isEmpty
        let status: TerminalStatus = gaps.isEmpty ? (empty ? .empty : .complete) : .partial
        var stages = [StageTiming(stage: "capture", startMS: 0, endMS: capture.stopMS ?? capture.drainedMS)]
        if let stop = capture.stopMS {
            stages.append(StageTiming(stage: "captureEnd", startMS: stop, endMS: capture.drainedMS))
        }
        // The engine owns capture and, in the local pipeline, drain and delivery.
        // For other stages keep the first observation of each name.
        var seen = Set(stages.map(\.stage))
        if capture.stopMS != nil { seen.insert("delivery") }
        for stage in source?.stageTimings ?? [] where seen.insert(stage.stage).inserted {
            stages.append(stage)
        }
        if capture.stopMS != nil {
            let start = stages.last?.endMS ?? capture.drainedMS
            stages.append(StageTiming(stage: "delivery", startMS: start, endMS: max(start, elapsedMS)))
        }
        return OriginalTranscript(meetingID: capture.request.meetingID, status: status,
                                  durationMS: capture.durationMS, words: words, turns: turns,
                                  speakerIDs: empty ? [] : source?.speakerIDs ?? [], gaps: gaps,
                                  configurationID: capture.request.configurationID, stageTimings: stages)
    }
}
