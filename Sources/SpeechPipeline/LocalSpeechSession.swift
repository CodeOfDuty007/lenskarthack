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
    private var stepSamples: Int
    private let windowMS: Int
    private let liveStepMS: (@Sendable () -> Int)?
    private var id: MeetingID?
    private var startup: Task<Void, Error>?
    private var reader: Task<Void, Never>?
    private var drain: Task<Void, Never>?
    private var cancelled = false

    private var rolling: PreviewAudioWindow
    private var endSample = 0
    private var nextStep = 0
    private var sequence = 0
    private var preview: Task<Void, Never>?
    private var pending = false
    private var previewVisible = true
    private var visibilityRevision: UInt64 = 0
    private var previewFailed = false
    private var cadence = PreviewCadence()

    public init(capture: any AudioCaptureSource, assets: any ModelAssetCatalog,
                live: any LiveRecognizer, final: any FinalRecognizer,
                diarizer: any SpeakerDiarizer, captions: any CaptionStage,
                transcript: any TranscriptStage, trace: RunTrace? = nil, mode: SpeakerCountMode = .automatic,
                windowMS: Int = 8_000, stepMS: Int = 1_000,
                liveStepMS: (@Sendable () -> Int)? = nil,
                nowMS: @escaping @Sendable () -> Int = { Int(ProcessInfo.processInfo.systemUptime * 1_000) }) {
        precondition(stepMS > 0 && stepMS <= windowMS && windowMS <= Int.max / 16)
        self.trace = trace
        let clock: @Sendable () -> Int = { trace?.now() ?? nowMS() }
        trace?.configure(assets: assets, windowMS: windowMS, stepMS: stepMS, mode: mode,
                         attributor: (transcript as? DefaultTranscriptStage)?.simple)
        self.capture = capture
        self.assets = assets
        self.live = live
        self.captions = captions
        rolling = PreviewAudioWindow(capacity: windowMS * 16)
        stepSamples = stepMS * 16
        self.windowMS = windowMS
        self.liveStepMS = liveStepMS
        nextStep = stepSamples
        let processing = FinalPass(recognizer: final, diarizer: diarizer, captions: captions,
                                   transcript: transcript,
                                   mode: mode, nowMS: clock, trace: trace)
        // Dynamic readiness is checked at start, before acquiring the microphone.
        engine = SessionEngine(readiness: .ready, nowMS: clock, continuousPCM: true) { await processing.run($0) }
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

    /// Only the UI needs the live decoder. Keep admitting every capture
    /// buffer on the original clock while hidden. UI lifecycle events can
    /// reach this actor out of order, so the most recent revision wins.
    public func setPreviewVisible(_ visible: Bool, revision: UInt64) async {
        guard revision > visibilityRevision, drain == nil, !cancelled else { return }
        visibilityRevision = revision
        guard previewVisible != visible else { return }
        previewVisible = visible
        pending = false
        rolling.reset()
        cadence = PreviewCadence()
        if visible {
            // Heat or power mode may have changed while previews were off.
            // Anchor the first update on fresh audio at the current rate.
            refreshPreviewStep()
            nextStep = endSample + stepSamples
        } else {
            preview?.cancel()
            await (live as? any PreviewReleasing)?.releasePreview()
        }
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
        rolling.reset()
        cadence = PreviewCadence()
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
            rolling.reset()
            cadence = PreviewCadence()
            pending = false
        case .samples(let start, let samples):
            let buffer = CaptureBuffer(startSample: start, samples: samples)
            guard await engine.accept(buffer, meetingID: meetingID) else {
                if !samples.isEmpty { await engine.recordGap(Gap(reason: .bufferLoss), meetingID: meetingID) }
                return
            }
            trace?.input(samples, at: start)
            if start != endSample {
                rolling.reset()
                cadence = PreviewCadence()
            }
            endSample = start + samples.count
            guard drain == nil, !cancelled, previewVisible else { return }
            rolling.append(samples)
            guard endSample >= nextStep else { return }
            // Recheck power and heat at most once per preview interval. A
            // transition must never cause a burst of catch-up calls. Always
            // retain the uninterrupted capture for the final pass.
            refreshPreviewStep()
            nextStep += ((endSample - nextStep) / stepSamples + 1) * stepSamples
            pending = true
            schedulePreview(meetingID)
        }
    }

    private func refreshPreviewStep() {
        guard let requested = liveStepMS?(), requested > 0, requested <= windowMS else { return }
        stepSamples = requested * 16
    }

    private enum PreviewUpdate {
        case meter
        case reading(LiveSnapshot?, empty: Bool)
        case failed
    }

    /// One decoder job in flight. Coalesce all intervening steps into the
    /// newest window instead of queuing stale work or starving slow decoders.
    private func schedulePreview(_ meetingID: MeetingID) {
        guard previewVisible, preview == nil, pending, drain == nil, !cancelled else { return }
        pending = false
        sequence += 1
        let window = ((endSample - rolling.count) / 16)..<(endSample / 16)
        let samples = rolling.snapshot()
        let level = min(1, Double(samples.suffix(stepSamples).reduce(Float.zero) { max($0, abs($1)) }))
        let decode = cadence.needsRecognition(samples, endSample: endSample)
        preview = Task { [weak self, live, captions, sequence, samples] in
            // Always rejoin the actor, including on a visibility cancellation.
            // Otherwise a suspended request can occupy the only preview slot.
            let update: PreviewUpdate
            if !decode || Task.isCancelled {
                update = .meter
            } else if let tokens = try? await live.recognize(samples: samples, windowStartMS: window.lowerBound),
                      !Task.isCancelled {
                let snapshot = await captions.snapshot(meetingID: meetingID, sequence: sequence,
                                                       window: window, micLevel: level, tokens: tokens)
                update = .reading(snapshot, empty: tokens.isEmpty)
            } else {
                update = .failed
            }
            await self?.previewFinished(update, meetingID: meetingID, elapsedMS: window.upperBound, micLevel: level)
        }
    }

    private func previewFinished(_ update: PreviewUpdate, meetingID: MeetingID,
                                 elapsedMS: Int, micLevel: Double) async {
        guard drain == nil, !cancelled else { return }
        guard previewVisible, !Task.isCancelled else {
            preview = nil
            schedulePreview(meetingID)
            return
        }
        switch update {
        case .meter:
            // Reuse the engine's last published text without a failure notice
            // or a fabricated caption vote. The clock and meter still advance.
            await engine.previewUnavailable(meetingID, sequence: sequence, elapsedMS: elapsedMS,
                                            micLevel: micLevel, notify: false)
        case .failed:
            cadence.observed(nil, empty: false)
            await engine.previewUnavailable(meetingID, sequence: sequence, elapsedMS: elapsedMS,
                                            micLevel: micLevel, notify: !previewFailed)
            previewFailed = true
        case .reading(let snapshot, let empty):
            previewFailed = false
            let current = snapshot?.sequence == sequence ? snapshot : nil
            cadence.observed(current, empty: empty)
            if let current { await engine.publish(current) }
        }
        preview = nil
        schedulePreview(meetingID)
    }
}
