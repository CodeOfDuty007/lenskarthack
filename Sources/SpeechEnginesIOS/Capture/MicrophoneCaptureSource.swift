/// Match the continuous ledger's limit on *missing* 16 kHz frames. A gap
/// that ends the stream needs no padding. Admitting audio beyond it would
/// force the ledger to reject the entire recording at Stop.
struct CaptureGapLimit: Sendable {
    private var skipped = 0
    private(set) var exceeded = false

    mutating func allowResume(from start: Int, to end: Int) -> Bool {
        guard !exceeded, start >= 0, end >= start, Int32(exactly: end) != nil else {
            exceeded = true
            return false
        }
        skipped += end - start
        exceeded = skipped / 16_000 > 7_200
        return !exceeded
    }
}

#if os(iOS)
@preconcurrency import AVFoundation
import Foundation
import MeetingContract
import SpeechPipeline

/// Use one instance per meeting. The app requests permission before start.
public actor MicrophoneCaptureSource: AudioCaptureSource {
    private let session = AVAudioSession.sharedInstance()
    private let engine = AVAudioEngine()
    private enum Change: Sendable {
        case configuration
        case interruption(began: Bool)
        case resumptionDenied
        case route
    }
    private var notifications: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var output: AsyncStream<CaptureEvent>.Continuation?
    private var tap: ConvertingTap?
    private var installed = false
    private var nextSample = 0
    private var gapLimit = CaptureGapLimit()
    private var origin = 0.0
    private var paused: GapReason?
    private let onInput: @Sendable (RecordingInput) -> Void
    private var selectedUID: String?

    public init(onInput: @escaping @Sendable (RecordingInput) -> Void = { _ in }) {
        self.onInput = onInput
    }

    public func readiness() async -> SpeechReadiness {
        switch AVAudioApplication.shared.recordPermission {
        case .undetermined: return .unavailable(.microphonePermissionRequired)
        case .denied: return .unavailable(.microphoneDenied)
        // iOS doesn't expose every input until a recording category is active.
        case .granted: return .ready
        @unknown default: return .unavailable(.microphoneUnavailable)
        }
    }

    public func start() async throws -> AsyncStream<CaptureEvent> {
        if case .unavailable(let failure) = await readiness() { throw failure }
        guard output == nil else { throw SpeechFailure.duplicateStart }
        let (stream, continuation) = AsyncStream<CaptureEvent>.makeStream()
        output = continuation
        nextSample = 0
        gapLimit = CaptureGapLimit()
        do {
            let options: AVAudioSession.CategoryOptions
            if #available(iOS 26.0, *) { options = .allowBluetoothHFP }
            else { options = .allowBluetooth }
            try session.setCategory(.record, mode: .measurement, options: options)
            try activateInput(preferGlasses: true)
            try installTap(continuation)
            observeChanges()
            origin = ProcessInfo.processInfo.systemUptime
            try engine.start()
            publishInput()
            return stream
        } catch {
            close()
            throw error as? SpeechFailure ?? SpeechFailure.captureFailed
        }
    }

    public func stop() { close() }

    private func describe(_ port: AVAudioSessionPortDescription) -> RecordingInput {
        if port.portType == .builtInMic { return .phone }
        return .external(name: port.portName, bluetooth: port.portType == .bluetoothHFP ||
                         port.portType == .bluetoothLE)
    }

    private func activateInput(preferGlasses: Bool) throws {
        try session.setActive(true)
        // Request an identified B input on Record. iOS may decline a route
        // request. Only currentRoute can confirm the microphone we received.
        if preferGlasses,
           let glasses = session.availableInputs?.first(where: { describe($0) == .glasses }),
           session.currentRoute.inputs.first?.uid != glasses.uid {
            try? session.setPreferredInput(glasses)
        }
        guard !session.currentRoute.inputs.isEmpty else { throw SpeechFailure.microphoneUnavailable }
    }

    private func publishInput() {
        guard engine.isRunning, installed, let input = session.currentRoute.inputs.first else {
            selectedUID = nil
            onInput(.inactive)
            return
        }
        selectedUID = input.uid
        onInput(describe(input))
    }

    private func installTap(_ continuation: AsyncStream<CaptureEvent>.Continuation) throws {
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw SpeechFailure.microphoneUnavailable
        }
        // detach() flushed and sealed the old converter. A new route may
        // have a different sample rate, layout or channel count.
        let tap = try ConvertingTap(format: format, output: continuation) { [weak self] sender, changed in
            Task { await self?.tapStopped(sender, formatChanged: changed) }
        }
        self.tap = tap
        tap.open(at: nextSample, gapLimit: gapLimit)
        if #available(iOS 27.0, *) {
            // A route can disappear between reading the format and installing
            // the tap. The throwing API lets start/restart handle this safely.
            try input.installAudioTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, time in
                tap.submit(buffer, time: time)
            }
        } else {
            input.installTap(onBus: 0, bufferSize: 1_024, format: format) { buffer, time in
                tap.submit(buffer, time: time)
            }
        }
        installed = true
        engine.prepare()
    }

    private func observeChanges() {
        // Serialize notifications so a quick begin/end pair cannot be reversed
        // by two independently scheduled tasks.
        let (changes, sender) = AsyncStream<Change>.makeStream()
        notifications = Task { [weak self] in
            for await change in changes {
                guard !Task.isCancelled, let self else { break }
                await self.handle(change)
            }
        }
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange,
                                           object: engine, queue: nil) { _ in
            sender.yield(.configuration)
        })
        if #available(iOS 27.0, *) {
            observers.append(center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification,
                                                object: session, queue: nil) { _ in
                sender.yield(.interruption(began: true))
            })
            observers.append(center.addObserver(forName: AVAudioSession.resumptionRecommendationNotification,
                                                object: session, queue: nil) { note in
                let context = note.userInfo?[AVAudioSession.resumptionContextKey] as? AVAudioSession.ResumptionContext
                sender.yield(context?.recommendation == .shouldResume
                             ? .interruption(began: false) : .resumptionDenied)
            })
        } else {
            observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                               object: session, queue: nil) { note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
                sender.yield(.interruption(began: type == .began))
            })
        }
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                           object: session, queue: nil) { _ in
            sender.yield(.route)
        })
    }

    private func handle(_ change: Change) {
        switch change {
        case .configuration:
            // Hardware format can change without a route notification.
            // Ignore queued changes already handled by a successful restart.
            guard output != nil, paused == nil, let tap,
                  !engine.isRunning || !tap.format.isEqual(engine.inputNode.outputFormat(forBus: 0)) else { return }
            switchInput()
        case .interruption(let began): interruption(began: began)
        case .resumptionDenied:
            if paused == .interruption { close() }
        case .route: routeChanged()
        }
    }

    private func interruption(began: Bool) {
        guard output != nil else { return }
        if began {
            if paused == nil {
                detach()
                guard !gapLimit.exceeded else { close(); return }
                paused = .interruption
                onInput(.interrupted)
            }
        } else if paused == .interruption {
            restart()
        }
    }

    private func routeChanged() {
        guard output != nil, paused == nil else { return }
        // Pairing an output or setting a preferred input can trigger our own
        // notification. A stable input must not turn that into a false gap.
        if let selectedUID, session.currentRoute.inputs.first?.uid == selectedUID, engine.isRunning,
           tap?.format.isEqual(engine.inputNode.outputFormat(forBus: 0)) == true { return }
        switchInput()
    }

    private func switchInput() {
        detach()
        guard !gapLimit.exceeded else { close(); return }
        paused = .inputLost
        restart()
    }

    private func restart() {
        guard let output, let paused else { return }
        let start = nextSample
        do {
            // Honor route changes made by iOS or the user during a take.
            try activateInput(preferGlasses: false)
            nextSample = max(start, Int((ProcessInfo.processInfo.systemUptime - origin) * 16_000))
            let resume = gapLimit.allowResume(from: start, to: nextSample)
            if resume { try installTap(output) }
            if nextSample > start || paused == .interruption {
                output.yield(.gap(Gap(startMS: start / 16, endMS: nextSample / 16, reason: paused)))
            }
            self.paused = nil
            guard resume else { close(); return }
            try engine.start()
            publishInput()
        } catch {
            if self.paused != nil { nextSample = start }
            else { self.paused = .inputLost }
            close()
        }
    }

    private func tapStopped(_ sender: ConvertingTap, formatChanged: Bool) {
        // An earlier route's worker may finish after its replacement went live.
        guard output != nil, installed, tap === sender else { return }
        if formatChanged { switchInput() }
        else { close() }
    }

    private func detach() {
        guard installed, let tap else { return }
        selectedUID = nil
        onInput(.inactive)
        tap.seal()
        engine.inputNode.removeTap(onBus: 0)
        installed = false
        engine.stop()
        (nextSample, gapLimit) = tap.drain()
    }

    private func close() {
        guard let output else { return }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        notifications?.cancel()
        notifications = nil
        detach()
        if let paused { output.yield(.gap(Gap(startMS: nextSample / 16, reason: paused))) }
        paused = nil
        tap = nil
        onInput(.inactive)
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        output.finish()
        self.output = nil
    }
}

/// The tap buffer is borrowed. Copy only its valid frames before returning.
/// Admission is locked through enqueue. Converter and sample state are confined
/// to the serial worker, including the end-of-stream flush after sealing.
private final class ConvertingTap: @unchecked Sendable {
    let format: AVAudioFormat
    private let converter: AVAudioConverter
    private let converted: AVAudioPCMBuffer
    private let output: AsyncStream<CaptureEvent>.Continuation
    private let onStop: @Sendable (ConvertingTap, Bool) -> Void
    private let worker = DispatchQueue(label: "meeting.capture.convert")
    private let admission = NSLock()
    private var accepting = false
    private var index = 0
    private var gapLimit = CaptureGapLimit()
    private var expectedTime: AVAudioFramePosition?
    private var failed = false

    init(format: AVAudioFormat, output: AsyncStream<CaptureEvent>.Continuation,
         onStop: @escaping @Sendable (ConvertingTap, Bool) -> Void) throws {
        guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000,
                                       channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: mono),
              let buffer = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: 4_096) else {
            throw SpeechFailure.captureFailed
        }
        self.format = format
        self.converter = converter
        self.converted = buffer
        self.output = output
        self.onStop = onStop
    }

    func open(at start: Int, gapLimit: CaptureGapLimit) {
        worker.sync {
            converter.reset()
            index = start
            self.gapLimit = gapLimit
            expectedTime = nil
        }
        admission.withLock { accepting = true }
    }

    private func admit(_ incoming: AVAudioFormat) -> Bool {
        guard accepting else { return false }
        guard incoming.isEqual(format) else {
            // A new-format buffer can arrive before the route notification.
            accepting = false
            onStop(self, true)
            return false
        }
        return true
    }

    @available(iOS 27.0, *)
    func submit(_ source: AVReadOnlyAudioPCMBuffer, time: AVAudioTime) {
        admission.withLock {
            guard source.frameLength > 0, admit(source.format) else { return }
            let position = time.isSampleTimeValid ? time.sampleTime : nil
            // The read-only buffer is Sendable. Convert its owned copy on the
            // worker, keeping allocation off the real-time callback.
            worker.async { self.process(AVAudioPCMBuffer(copying: source), position: position) }
        }
    }

    func submit(_ source: AVAudioPCMBuffer, time: AVAudioTime) {
        admission.withLock {
            guard source.frameLength > 0, admit(source.format) else { return }
            guard let copy = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: source.frameLength) else {
                worker.async { self.fail() }
                return
            }
            copy.frameLength = source.frameLength
            let buffers = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
            let input = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
            for i in buffers.indices {
                guard let to = buffers[i].mData, let from = input[i].mData,
                      input[i].mDataByteSize >= buffers[i].mDataByteSize else {
                    worker.async { self.fail() }
                    return
                }
                memcpy(to, from, Int(buffers[i].mDataByteSize))
            }
            let position = time.isSampleTimeValid ? time.sampleTime : nil
            worker.async { self.process(copy, position: position) }
        }
    }

    func seal() { admission.withLock { accepting = false } }

    func drain() -> (Int, CaptureGapLimit) {
        worker.sync {
            convert(nil)
            return (index, gapLimit)
        }
    }

    private func process(_ buffer: AVAudioPCMBuffer, position: AVAudioFramePosition?) {
        guard !failed else { return }
        if let position, let expectedTime, position != expectedTime {
            convert(nil)
            guard !failed else { return }
            converter.reset()
            let missing = max(0, position - expectedTime)
            let end = index + Int(Double(missing) * 16_000 / format.sampleRate)
            output.yield(.gap(Gap(startMS: index / 16, endMS: end / 16, reason: .bufferLoss)))
            // Include tap losses in the same budget across route changes.
            // This closed gap is the last event. Do not emit another open gap.
            guard gapLimit.allowResume(from: index, to: end) else {
                failed = true
                onStop(self, false)
                return
            }
            index = end
        }
        expectedTime = position.map { $0 + AVAudioFramePosition(buffer.frameLength) }
        convert(buffer)
    }

    private func convert(_ input: AVAudioPCMBuffer?) {
        var supplied = false
        while !failed {
            converted.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: converted, error: &error) { _, flag in
                guard let input else { flag.pointee = .endOfStream; return nil }
                guard !supplied else { flag.pointee = .noDataNow; return nil }
                supplied = true
                flag.pointee = .haveData
                return input
            }
            guard status != .error, error == nil else { fail(); return }
            let count = Int(converted.frameLength)
            if count > 0, let channel = converted.floatChannelData?[0] {
                let pcm = UnsafeMutableBufferPointer(start: channel, count: count)
                guard SpeechPCM.prepare(pcm) else { fail(); return }
                let values = Array(pcm)
                output.yield(.samples(startSample: index, samples: values))
                index += count
            }
            if status != .haveData { return }
            if count == 0 { fail(); return }
        }
    }

    private func fail() {
        guard !failed else { return }
        failed = true
        output.yield(.gap(Gap(startMS: index / 16, reason: .inputLost)))
        onStop(self, false)
    }
}
#endif
