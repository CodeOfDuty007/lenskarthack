import Foundation
import MeetingContract
import MeetingSession

/// One instance, one successful start, one event consumer. Use fresh capture
/// and stateful stage instances for every meeting.
public actor LocalSpeechSession: SpeechSession {
    public nonisolated let events: AsyncStream<SpeechEvent>
    private let engine: SessionEngine
    private let trace: RunTrace?
    private let assets: any ModelAssetCatalog
    private let capture: any AudioCaptureSource
    private let live: any LiveRecognizer
    private let captions: any CaptionStage
    private let windowSamples: Int
    private let stepSamples: Int
    private var id: MeetingID?
    private var startup: Task<Void, Error>?
    private var reader: Task<Void, Never>?
    private var drain: Task<Void, Never>?
    private var cancelled = false

    private var rolling: [Float] = []
    private var endSample = 0
    private var nextStep = 0
    private var sequence = 0
    private var preview: Task<Void, Never>?
    private var pending = false
    private var previewFailed = false

    public init(capture: any AudioCaptureSource, assets: any ModelAssetCatalog,
                live: any LiveRecognizer, final: any FinalRecognizer,
                diarizer: any SpeakerDiarizer, captions: any CaptionStage,
                transcript: any TranscriptStage, trace: RunTrace? = nil, mode: SpeakerCountMode = .automatic,
                windowMS: Int = 8_000, stepMS: Int = 1_000,
                nowMS: @escaping @Sendable () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1_000) }) {
        precondition(stepMS > 0 && stepMS <= windowMS && windowMS <= Int.max / 16)
        self.trace = trace
        let clock: @Sendable () -> Int = { trace?.now() ?? nowMS() }
        trace?.configure(assets: assets, windowMS: windowMS, stepMS: stepMS, mode: mode,
                         thresholds: (transcript as? DefaultTranscriptStage)?.attributor.thresholds)
        self.capture = capture
        self.assets = assets
        self.live = live
        self.captions = captions
        windowSamples = windowMS * 16
        stepSamples = stepMS * 16
        nextStep = stepSamples
        let processing = FinalPass(recognizer: final, diarizer: diarizer, captions: captions,
                                   transcript: transcript,
                                   mode: mode, nowMS: clock, trace: trace)
        // Dynamic readiness is checked at start, before acquiring the microphone.
        engine = SessionEngine(readiness: .ready, nowMS: clock) { await processing.run($0) }
        events = engine.events
    }

    public func readiness() async -> SpeechReadiness {
        let status = await assets.readiness()
        guard status == .ready else { return status }
        return await capture.readiness()
    }

    public func start(_ request: SessionStart) async throws {
        guard id == nil else { throw SpeechFailure.duplicateStart }
        id = request.meetingID
        cancelled = false
        let task = Task { try await open(request) }
        startup = task
        defer { startup = nil }
        do { try await task.value }
        catch {
            id = nil
            throw error
        }
    }

    private func open(_ request: SessionStart) async throws {
        if case .unavailable(let reason) = await readiness() { throw reason }
        try Task.checkCancellation()
        let stream: AsyncStream<CaptureEvent>
        if let trace {
            await engine.observe(emission: { trace.emitted($0) }, terminal: { trace.delivered($0) })
            trace.stamp("micRequest")
        }
        do { stream = try await capture.start() }
        catch { throw error as? SpeechFailure ?? SpeechFailure.captureFailed }
        if let trace { trace.started(request.meetingID, at: trace.now()) }
        // The stream buffers frames arriving during the start acknowledgement.
        try await engine.start(request)
        let meetingID = request.meetingID
        reader = Task { [weak self] in
            var lastWasGap = false
            for await event in stream {
                guard !Task.isCancelled, let self else { break }
                if case .gap = event { lastWasGap = true } else { lastWasGap = false }
                await self.consume(event, meetingID: meetingID)
            }
            await self?.sourceEnded(meetingID, lastWasGap: lastWasGap)
        }
    }

    private func sourceEnded(_ meetingID: MeetingID, lastWasGap: Bool) async {
        guard drain == nil, !cancelled else { return }
        if !lastWasGap {
            await engine.recordGap(Gap(startMS: endSample / 16, reason: .inputLost), meetingID: meetingID)
        }
        // Do not await the drain from its own reader.
        beginStop(meetingID)
    }

    public func requestStop() async {
        guard let id else { return }
        trace?.stamp("stopRequest")
        if let startup { do { try await startup.value } catch { return } }
        beginStop(id)
        await drain?.value
    }

    public func cancel() async {
        guard let id else { return }
        cancelled = true
        if let startup {
            startup.cancel()
            do { try await startup.value } catch { return }
        }
        beginStop(id)
        reader?.cancel()
        // The terminal acknowledgement permits the next meeting to acquire
        // the microphone. Wait for release, never for in-flight recognition.
        await drain?.value
        await engine.cancel()
    }

    public func cleanup(_ meetingID: MeetingID) async {
        guard id == meetingID else { return }
        await cancel()
        // A cancelled terminal may already be visible. Deletion waits for
        // both audio readers, including decoders that ignore cancellation.
        await engine.cleanup(meetingID)
        await preview?.value
        preview = nil
    }

    private func beginStop(_ meetingID: MeetingID) {
        guard drain == nil else { return }
        preview?.cancel()
        pending = false
        rolling = []
        drain = Task {
            await engine.beginDrain(meetingID)
            await captions.freeze()
            await capture.stop()
            await reader?.value
            trace?.stamp("drainEnd")
            reader = nil
            if !cancelled { await engine.requestStop() }
        }
    }

    private func consume(_ event: CaptureEvent, meetingID: MeetingID) async {
        switch event {
        case .gap(let gap):
            await engine.recordGap(gap, meetingID: meetingID)
            rolling = []
            pending = false
        case .samples(let start, let samples):
            let buffer = CaptureBuffer(startSample: start, samples: samples)
            guard await engine.accept(buffer, meetingID: meetingID) else {
                if !samples.isEmpty { await engine.recordGap(Gap(reason: .bufferLoss), meetingID: meetingID) }
                return
            }
            trace?.input(samples, at: start)
            if start != endSample { rolling = [] }
            endSample = start + samples.count
            guard drain == nil, !cancelled else { return }
            rolling.append(contentsOf: samples.suffix(windowSamples))
            if rolling.count > windowSamples { rolling.removeFirst(rolling.count - windowSamples) }
            guard endSample >= nextStep else { return }
            nextStep = (endSample / stepSamples + 1) * stepSamples
            pending = true
            schedulePreview(meetingID)
        }
    }

    /// One decoder job in flight. Coalesce all intervening steps into the
    /// newest window instead of queuing stale work or starving slow decoders.
    private func schedulePreview(_ meetingID: MeetingID) {
        guard preview == nil, pending, drain == nil, !cancelled else { return }
        pending = false
        sequence += 1
        let window = ((endSample - rolling.count) / 16)..<(endSample / 16)
        let level = Double(rolling.suffix(stepSamples).reduce(Float.zero) { max($0, abs($1)) })
        preview = Task { [weak self, live, captions, sequence, samples = rolling] in
            guard !Task.isCancelled else { return }
            let tokens = try? await live.recognize(samples: samples, windowStartMS: window.lowerBound)
            guard !Task.isCancelled else { return }
            let snapshot: LiveSnapshot?
            if let tokens {
                snapshot = await captions.snapshot(meetingID: meetingID, sequence: sequence,
                                                   window: window, micLevel: min(1, level), tokens: tokens)
            } else {
                snapshot = nil
            }
            await self?.previewFinished(snapshot, failed: tokens == nil, meetingID: meetingID,
                                        elapsedMS: window.upperBound, micLevel: min(1, level))
        }
    }

    private func previewFinished(_ snapshot: LiveSnapshot?, failed: Bool, meetingID: MeetingID,
                                 elapsedMS: Int, micLevel: Double) async {
        guard drain == nil, !cancelled else { return }
        if failed {
            await engine.previewUnavailable(meetingID, sequence: sequence, elapsedMS: elapsedMS,
                                            micLevel: micLevel, notify: !previewFailed)
        }
        previewFailed = failed
        if let snapshot, snapshot.sequence == sequence { await engine.publish(snapshot) }
        preview = nil
        schedulePreview(meetingID)
    }
}
