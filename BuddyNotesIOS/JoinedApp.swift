import SwiftUI
import Foundation
import CryptoKit
@preconcurrency import AVFoundation
#if DEVICE_KIT
import QuartzCore
import UIKit
#endif
import MeetingContract
import SpeechPipeline
#if canImport(SpeechEnginesIOS)
import SpeechEnginesIOS
#endif

/// One owner per application. The microphone is acquired only on an explicit
/// Record tap. All capture, inference, notes and history stay on the device.
@main
@MainActor
struct JoinedApp: App {
    @StateObject private var host = JoinedHost()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            JoinedRoot(host: host, product: host.product)
                .onChange(of: phase, initial: true) { _, next in host.scene(next) }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                    host.protectedDataAvailable()
                }
        }
    }
}

@MainActor
private struct JoinedRoot: View {
    @ObservedObject var host: JoinedHost
    @ObservedObject var product: MeetingProduct
    @Environment(\.openURL) private var openURL
    @State private var offeredFile: URL?

    var body: some View {
        BetaSession(recorder: product)
            .environmentObject(host)
            .modifier(AgentSyncDriver(model:product))
            .onOpenURL { url in
                // External document opens never replace a current meeting.
                // Hold only the URL until the library returns and the user
                // explicitly chooses Import. Non-file callback URLs are ignored.
                if RecordingFile.acceptsOpenURL(url) { offeredFile = url }
            }
            .safeAreaInset(edge: .top, spacing: 0) {
                if product.phase == .idle, product.deletingID == nil,
                   host.importID == nil, let file = offeredFile {
                    CaptureOpenOffer(file: file) {
                        if host.importRecording(file) { offeredFile = nil }
                    } cancel: {
                        offeredFile = nil
                    }
                } else if product.phase == .idle, let recovery = host.recovery {
                    Button(recovery == .settings ? "Open microphone settings" : "Check recorder again") {
                        if recovery == .settings {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        } else {
                            host.prepare()
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .tint(.primary)
                }
            }
    }
}

private struct JoinedRig: Sendable {
    let assets: LocalModelAssets
    let trace: RunTrace?

    func models(_ options: CaptureOptions, progress: InferenceProgress,
                reading: @escaping SessionInference.Reading, sections: SessionInference.Section? = nil) -> SessionInference {
        let base: SessionInference.LiveFactory = {
            try JoinedSpeech.checked([.liveRecognition], rig: self) {
                try WhisperLiveRecognizer(assets: assets, threads: 4).configured(for: options.language)
            }
        }
        return SessionInference(preview: options.language.usesTurboPreview ? nil : base, final: {
            try JoinedSpeech.checked([.finalRecognition], rig: self) {
                try WhisperFinalRecognizer(assets: assets, threads: 4, progress: progress, sections:sections).configured(for: options.language)
            }
        }, speaker: {
            try JoinedSpeech.checked([.segmentation, .embedding], rig: self) {
                try VoiceDiarizer(assets: assets, progress: progress, meetingAssets: {
                    try JoinedSpeech.meetingAssets(self)
                })
            }
        }, progress: progress, reading: reading)
    }

    func session(_ options: CaptureOptions, progress: InferenceProgress,
                 reading: @escaping SessionInference.Reading,
                 onInput: @escaping @Sendable (RecordingInput) -> Void) -> LocalSpeechSession {
        let models = models(options, progress: progress, reading: reading)
        return LocalSpeechSession.make(
            capture: MicrophoneCaptureSource(onInput: onInput), assets: assets,
            live: models, final: models, diarizer: models, trace: trace, mode: options.mode,
            windowMS: 8_000, stepMS: options.stepMS,
            liveStepMS: { CaptureOptions.currentInterval(for: options.language) }
        )
    }
}

private struct CaptureOptions: Sendable {
    let language: WhisperLanguage
    let count: Int
    let stepMS: Int
    let keepRecording: Bool
    var mode: SpeakerCountMode { count == 0 ? .automatic : .knownDiagnostic(count) }

    init() {
        let preferences = UserDefaults.standard
        keepRecording = preferences.bool(forKey: BetaSettingsView.backgroundKey)
        let selected = preferences.integer(forKey: "buddy.recording.speakerCount")
        count = [2, 3, 4].contains(selected) ? selected : 0
        language = WhisperLanguage(rawValue: preferences.string(forKey: CaptureLanguageSection.key) ?? "") ?? .automatic
        stepMS = Self.currentInterval(for: language)
    }

    static func currentInterval(for language: WhisperLanguage) -> Int {
        let process = ProcessInfo.processInfo
        let thermal = process.thermalState
        return language.previewStepMS(savingPower: process.isLowPowerModeEnabled || thermal == .serious,
                                      critical: thermal == .critical)
    }

    func request(_ id: UUID, date: Date, imported: Bool) -> SessionStart {
        let label = count == 0 ? "auto" : "selected\(count)"
        let path = imported ? "file" : (language.usesTurboPreview ? "turboQ50" : "baseQ51") + "-w8000-s\(stepMS)"
        return SessionStart(
            meetingID: MeetingID(rawValue: id.uuidString), localStart: date,
            timeZoneID: TimeZone.current.identifier,
            configurationID: "b28-\(path)-turboQ50-\(language.rawValue)-\(label)-adaptive-speakers-on300-off500"
        )
    }
}

/// The build copies the four core models and a long-meeting model to the signed
/// application. Verify the fixed local payloads once per process. Never read
/// remote URLs or emit model paths, native errors, speech or device details.
private enum JoinedSpeech {
    private static let files: [(SpeechAsset, String, String)] = [
        (.liveRecognition, "ggml-base-q5_1.bin",
         "422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898"),
        (.finalRecognition, "ggml-large-v3-turbo-q5_0.bin",
         "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"),
        (.segmentation, "model.onnx",
         "220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079"),
        (.embedding, "speaker-vector.onnx",
         "f1ee61be04000b50392a63442e5dd9feaea7e81dddd494d3647cf1c3d88a1498")
    ]

    private static func verify(_ url: URL, digest: String, role: SpeechAsset) throws {
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            var hash = SHA256()
            while let block = try file.read(upToCount: 1 << 20), !block.isEmpty {
                try Task.checkCancellation()
                hash.update(data: block)
            }
            let value = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard value == digest else { throw SpeechFailure.invalidAsset(role) }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw SpeechFailure.invalidAsset(role)
        }
    }

    /// Preflight file metadata only. Opening history or searching it should
    /// never read the hundreds of megabytes of model payloads.
    static func load() async throws -> JoinedRig {
        #if DEVICE_KIT
        let trace = RunTrace(build: Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0,
                             revision: "e79df0c946d1a08b76b54c5c83b45331c465e47c")
        #else
        let trace: RunTrace? = nil
        #endif
        let root = Bundle.main.resourceURL ?? Bundle.main.bundleURL
        let assets = LocalModelAssets(files: Dictionary(uniqueKeysWithValues: files.map {
            ($0.0, root.appendingPathComponent($0.1))
        }))
        if case .unavailable(let problem) = await assets.readiness() { throw problem }
        try Task.checkCancellation()
        return JoinedRig(assets: assets, trace: trace)
    }

    /// The installed bundle is immutable during this process. Only remember
    /// successful checks. A cancellation never marks a partial hash as valid.
    private final class Integrity: @unchecked Sendable {
        private let lock = NSLock()
        private var checked = Set<String>()

        func ensure(_ role: SpeechAsset, at url: URL, digest: String) throws {
            try lock.withLock {
                guard !checked.contains(digest) else { return }
                try JoinedSpeech.verify(url, digest: digest, role: role)
                checked.insert(digest)
            }
        }
    }
    private static let integrity = Integrity()

    static func meetingAssets(_ rig: JoinedRig) throws -> LocalModelAssets {
        guard let folder = rig.assets.url(for: .embedding)?.deletingLastPathComponent(),
              let segments = rig.assets.url(for: .segmentation) else { throw SpeechFailure.missingAsset(.embedding) }
        let url = folder.appendingPathComponent("speaker-campplus.onnx")
        try integrity.ensure(.embedding, at: url,
            digest: "98daf9bcf1c8abf3db374fec4c27a5eda7c58705bb3f180d057b085a72a88bb5")
        return LocalModelAssets(files: [.segmentation: segments, .embedding: url])
    }

    /// Called on the inference actor immediately before a model is needed.
    static func checked<T>(_ roles: [SpeechAsset], rig: JoinedRig, _ make: () throws -> T) throws -> T {
        for role in roles {
            try Task.checkCancellation()
            guard let url = rig.assets.url(for: role), let entry = files.first(where: { $0.0 == role })
            else { throw SpeechFailure.missingAsset(role) }
            try integrity.ensure(role, at: url, digest: entry.2)
        }
        #if DEVICE_KIT
        for role in roles {
            if let url = rig.assets.url(for: role), let entry = files.first(where: { $0.0 == role }) {
                rig.trace?.beginModel(role, url: url, sha256: entry.2)
            }
        }
        var success = false
        defer { for role in roles { rig.trace?.endModel(role, loaded: success) } }
        #endif
        let value = try make()
        #if DEVICE_KIT
        success = true
        #endif
        return value
    }

    static func message(_ failure: SpeechFailure) -> String {
        switch failure {
        case .microphoneDenied, .microphonePermissionRequired:
            return "Allow microphone access in Settings, then return here."
        case .microphoneUnavailable:
            return "No microphone is available. Check your audio input and try again."
        case .captureFailed:
            return "Recording could not start. Finish any active call and try again."
        case .missingAsset(let asset), .invalidAsset(let asset):
            let name: String
            switch asset {
            case .liveRecognition: name = "live transcription"
            case .finalRecognition: name = "final transcription"
            case .segmentation: name = "speaker segmentation"
            case .embedding: name = "voice comparison"
            }
            return "The local \(name) model is missing or invalid. Reinstall the full app build."
        case .recognitionFailed:
            return "Local transcription is unavailable. Check the recorder again."
        case .attributionFailed:
            return "Speaker identification could not start. Check the local speaker models."
        case .duplicateStart:
            return "The microphone is already in use. Finish the current recording first."
        }
    }
}

@MainActor
final class JoinedHost: ObservableObject {
    enum Recovery { case settings, retry }
    @Published private(set) var recovery: Recovery?
    @Published private(set) var importID: UUID?
    @Published private(set) var microphone: RecordingInput = .inactive
    private var hadExternalInput = false

    var visibleInput: RecordingInput? {
        switch microphone {
        case .inactive, .phone: return hadExternalInput ? microphone : nil
        case .interrupted, .glasses, .accessory: return microphone
        }
    }
    let product: MeetingProduct
    private let adapter: HandoffAdapter
    private var sceneState = ScenePhase.inactive
    private var preparing: Task<Void, Never>?
    private var releasing: Task<Void, Never>?
    private var releasingID: UUID?
    private var standby: JoinedRig?
    private var consumer: Task<Void, Never>?
    private var pendingStart: CheckedContinuation<Void, Never>?
    private var inputReader: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var active: (id: UUID, session: LocalSpeechSession, keepRecording: Bool)?
    private var visibilityRevision: UInt64 = 0
    private var compactMeeting: UUID?
    private var stopPending = false
    #if DEVICE_KIT
    private var diagnostics: JoinedDiagnostics?
    #endif

    init() {
        let product = MeetingProduct(backgroundReads:true)
        self.product = product
        adapter = HandoffAdapter(product: product)
        product.requestFinishingTime = { expired in
            let application = UIApplication.shared
            let handle = application.beginBackgroundTask(withName:"Finish meeting") {
                Task { @MainActor in expired() }
            }
            guard handle != .invalid else { return nil }
            return { application.endBackgroundTask(handle) }
        }
        product.beforeDelete = { [weak self] id in await self?.drainBeforeDelete(id) }
        #if DEVICE_KIT
        product.onScreenUpdate = { [weak self] id, stage in
            guard let self, self.sceneState == .active, self.diagnostics?.id == id else { return }
            self.diagnostics?.screen(stage)
        }
        #endif
        product.connect(availability: "Preparing on-device recording…",
            start: { [weak self] id in self?.start(id) },
            stop: { [weak self] id in self?.stop(id) },
            clear: { [weak self] id in self?.clear(id) })
    }

    /// Restoring the library during capture should cost no live inference.
    /// The stream and capture clock remain active. Scene changes and sheet
    /// changes share one revision sequence to protect fast hide/show taps.
    func setCompactRecording(_ compact: Bool, for id: UUID) {
        guard active?.id == id, product.meetingID == id, product.phase == .recording else { return }
        compactMeeting = compact ? id : nil
        updatePreviewVisibility()
    }

    private func updatePreviewVisibility() {
        guard let run = active, product.phase == .recording || product.phase == .asking else { return }
        let visible = compactMeeting != run.id && sceneState == .active
        visibilityRevision &+= 1
        let revision = visibilityRevision
        product.setCaptionsVisible(visible, for: run.id)
        Task { await run.session.setPreviewVisible(visible, revision: revision) }
    }

    func scene(_ phase: ScenePhase) {
        sceneState = phase
        #if DEVICE_KIT
        if phase != .active { diagnostics?.stopDisplay() }
        #endif
        // Snapshot the preference on Record. Never initiate microphone
        // access when leaving the foreground or change a take mid-session.
        if active?.keepRecording == true || product.phase == .recording {
            updatePreviewVisibility()
        }
        switch phase {
        case .active:
            resumePendingStart()
            if UIApplication.shared.isProtectedDataAvailable { protectedDataAvailable() }
            prepare()
        case .background:
            if product.phase == .recording, active?.keepRecording != true {
                product.stop()
            } else if product.phase == .asking, let id = active?.id {
                product.cancelled(id)
            }
        default:
            break
        }
    }

    func protectedDataAvailable() {
        product.retryPendingSave()
        product.retryHistoryIfNeeded()
    }

    // The permission sheet can dismiss before the scene is interactive.
    // Hold only the current Record request. Cancellation (including a trip
    // to the background) wakes this task so microphone cleanup can join it.
    private func canStartInForeground(_ id: UUID) async -> Bool {
        while sceneState == .inactive, active?.id == id, !Task.isCancelled {
            await withCheckedContinuation { pendingStart = $0 }
        }
        return sceneState == .active && active?.id == id && product.meetingID == id &&
            product.phase == .asking && !Task.isCancelled
    }

    private func resumePendingStart() {
        let waiting = pendingStart
        pendingStart = nil
        waiting?.resume()
    }

    func prepare() {
        guard sceneState == .active, product.phase == .idle, active == nil, importID == nil,
              preparing == nil, releasing == nil else { return }
        recovery = nil
        guard let purpose = Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") as? String,
              !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            product.setAvailability("This build is missing its microphone permission description. Reinstall the full app.")
            return
        }
        // A Files-only user need never see a microphone permission dialog.
        // The system prompt belongs to the first explicit Record tap.
        if AVAudioApplication.shared.recordPermission == .denied {
            unavailable(.microphoneDenied)
            return
        }
        product.setAvailability("Checking recorder…")
        preparing = Task { [weak self] in
            guard let self else { return }
            defer { self.preparing = nil }
            do {
                self.standby = try await self.rig()
                if self.importID == nil { self.product.setAvailability(nil) }
            } catch {
                if self.importID == nil { self.unavailable(error as? SpeechFailure ?? .recognitionFailed) }
            }
        }
    }

    private func rig() async throws -> JoinedRig {
        if let standby { return standby }
        let loading = Task.detached(priority: .userInitiated) {
            try await JoinedSpeech.load()
        }
        let ready = try await withTaskCancellationHandler {
            try await loading.value
        } onCancel: { loading.cancel() }
        return ready
    }

    private func reading(for id: UUID) -> SessionInference.Reading {
        { [weak self] owner, passages in
            guard UUID(uuidString: owner.rawValue) == id else { return }
            Task { @MainActor [weak self] in
                self?.product.offerReading(id, passages: passages)
            }
        }
    }

    private func progress(for id: UUID) -> InferenceProgress {
        InferenceProgress { [weak self] update in
            let label: String
            switch update.stage {
            case .transcribing: label = "Transcribing"
            case .separating: label = "Separating voices"
            case .refining: label = "Checking speaker changes"
            case .matching: label = "Matching voices"
            }
            let suffix = (1...99).contains(update.percent) ? " · \(update.percent)%" : "…"
            Task { @MainActor [weak self] in
                self?.product.inferenceProgress(id, order: update.order, message: label + suffix)
            }
        }
    }

    @discardableResult
    func importRecording(_ url: URL) -> Bool {
        let id = UUID()
        let options = CaptureOptions()
        let selectedAt = Date()
        guard url.isFileURL, active == nil, importID == nil, importTask == nil,
              product.beginImport(id, recordedAt: selectedAt) else { return false }
        importID = id
        recovery = nil
        product.setAvailability("Importing recording…")
        importTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.adapter.clear(id)
                self.importTask = nil
                self.importID = nil
                self.prepare()
            }
            do {
                let file = try await RecordingFile.read(url)
                try Task.checkCancellation()
                let recordedAt = file.recordedAt ?? selectedAt
                self.product.setImportDate(id, recordedAt: recordedAt)
                self.product.processing(id, message: "Preparing transcription…")
                // A selection can arrive while the previous session is
                // releasing its worker or during the initial file check.
                await self.releasing?.value
                await self.preparing?.value
                try Task.checkCancellation()
                let rig = try await self.rig()
                try Task.checkCancellation()
                self.standby = nil
                let request = options.request(id, date: recordedAt, imported: true)
                self.adapter.begin(id, configuration: request.configurationID)
                self.product.processing(id, message: "Transcribing recording…")
                let sections: SessionInference.Section = { @MainActor [weak self] throughMS, passages in
                    guard let self, self.importID == id, !Task.isCancelled else { return }
                    self.product.offerSection(id, throughMS: throughMS, passages: passages)
                }
                let models = rig.models(options, progress:self.progress(for:id), reading:self.reading(for:id),
                                        sections:sections)
                let outcome = await ImportedSpeech.transcribe(
                    request, samples: file.samples, final: models,
                    diarizer: models, mode: options.mode, trace: rig.trace
                )
                try Task.checkCancellation()
                guard self.product.meetingID == id, self.importID == id else { return }
                if case .complete(let source) = outcome, source.status == .empty {
                    self.product.fail(id, reason: "No clear speech was found in this file. Choose another recording.")
                } else {
                    self.adapter.receive(.terminal(meetingID: request.meetingID, outcome: outcome), id: id)
                }
            } catch is CancellationError {
                self.product.cancelled(id)
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? RecordingFileError)?.errorDescription
                    ?? JoinedSpeech.message(error as? SpeechFailure ?? .recognitionFailed)
                self.product.fail(id, reason: message)
            }
        }
        return true
    }

    func cancelImport() {
        guard let id = importID, product.meetingID == id, product.phase == .processing else { return }
        product.cancelled(id)
    }

    private func unavailable(_ failure: SpeechFailure) {
        product.setAvailability(JoinedSpeech.message(failure))
        recovery = failure == .microphoneDenied || failure == .microphonePermissionRequired ? .settings : .retry
    }

    private func start(_ id: UUID) {
        guard product.phase == .asking, product.meetingID == id else { return }
        guard sceneState == .active, let rig = standby, active == nil, importID == nil, releasing == nil else {
            product.fail(id, reason: "Bring the app to the front and let the recorder finish preparing.")
            return
        }
        let options = CaptureOptions()
        let request = options.request(id, date: Date(), imported: false)
        let (inputs, sender) = AsyncStream<RecordingInput>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let session = rig.session(options, progress: progress(for: id), reading: reading(for: id)) {
            input in sender.yield(input)
        }
        standby = nil
        #if DEVICE_KIT
        diagnostics?.stopDisplay()
        diagnostics = rig.trace.map { JoinedDiagnostics(id: id, trace: $0, product: product) }
        #endif
        compactMeeting = nil
        active = (id, session, options.keepRecording)
        inputReader = Task { [weak self] in
            for await input in inputs {
                guard !Task.isCancelled, self?.active?.id == id else { break }
                switch input {
                case .glasses, .accessory: self?.hadExternalInput = true
                default: break
                }
                self?.microphone = input
            }
        }
        stopPending = false
        product.setAvailability("Recorder in use.")
        adapter.begin(id, configuration: request.configurationID)
        consumer = Task { [weak self] in
            // Subscribe before starting. Hold the first buffered event until
            // the capture acknowledgement has put B into its recording phase.
            var iterator = session.events.makeAsyncIterator()
            do {
                guard await self?.canStartInForeground(id) == true else { return }
                if AVAudioApplication.shared.recordPermission == .undetermined {
                    _ = await AVAudioApplication.requestRecordPermission()
                    guard await self?.canStartInForeground(id) == true else { return }
                }
                guard AVAudioApplication.shared.recordPermission == .granted else {
                    self?.product.cancelled(id)
                    self?.unavailable(.microphoneDenied)
                    return
                }
                try await session.start(request)
                guard !Task.isCancelled, self?.active?.id == id else {
                    await session.cleanup(request.meetingID)
                    return
                }
                self?.product.recordingBegan(id, continuesWhenLocked: options.keepRecording)
                while let event = await iterator.next() {
                    guard !Task.isCancelled, self?.active?.id == id else { return }
                    guard event.meetingID == request.meetingID else { continue }
                    self?.adapter.receive(event, id: id)
                    if case .terminal = event {
                        self?.clear(id)
                        return
                    }
                }
                if !Task.isCancelled, self?.active?.id == id {
                    self?.product.fail(id, reason: "Audio capture ended without a transcript. Try again.")
                    self?.clear(id)
                }
            } catch {
                guard self?.active?.id == id else { return }
                let reason = error as? SpeechFailure ?? .captureFailed
                self?.product.fail(id, reason: JoinedSpeech.message(reason))
                self?.clear(id)
            }
        }
    }

    private func stop(_ id: UUID) {
        guard let run = active, run.id == id, !stopPending else { return }
        stopPending = true
        #if DEVICE_KIT
        // Backgrounding can stop capture too. It is never a measured tap.
        if sceneState == .active, diagnostics?.id == id { diagnostics?.trace.mark(.stopTap) }
        #endif
        Task { await run.session.requestStop() }
    }

    /// The terminal is delivered promptly. Only deletion waits for the last
    /// reader, even when a native decoder has ignored task cancellation.
    private func drainBeforeDelete(_ id: UUID) async {
        if importID == id {
            let worker = importTask
            worker?.cancel()
            await worker?.value
        }
        if active?.id == id { clear(id) }
        if releasingID == id, let release = releasing { await release.value }
        #if DEVICE_KIT
        if diagnostics?.id == id {
            diagnostics?.stopDisplay()
            diagnostics = nil
        }
        await JoinedDiagnostics.remove(id)
        #endif
    }

    private func clear(_ id: UUID) {
        if importID == id {
            importTask?.cancel()
            product.setAvailability("Closing recording…")
            return
        }
        guard let run = active, run.id == id else {
            // A history deletion cannot tear down someone else's live session.
            prepare()
            return
        }
        active = nil
        compactMeeting = nil
        inputReader?.cancel()
        inputReader = nil
        hadExternalInput = false
        microphone = .inactive
        adapter.clear(id)
        let reader = consumer
        reader?.cancel()
        resumePendingStart()
        consumer = nil
        stopPending = false
        product.setAvailability("Releasing the microphone…")
        releasingID = id
        releasing = Task { [weak self] in
            await run.session.cleanup(MeetingID(rawValue: id.uuidString))
            // Also cover cancellation racing a startup which had not yet
            // registered its meeting ID with the session actor.
            await reader?.value
            guard let self, self.releasingID == id else { return }
            #if DEVICE_KIT
            if self.diagnostics?.id == id { self.diagnostics?.save() }
            #endif
            self.releasingID = nil
            self.releasing = nil
            self.prepare()
        }
    }
}

#if DEVICE_KIT
/// Internal qualification only. A fresh clock belongs to one capture. Never
/// serialize RunTrace.Report directly: it contains a meeting identifier.
@MainActor
private final class JoinedDiagnostics: NSObject {
    let id: UUID
    let trace: RunTrace
    private weak var product: MeetingProduct?
    private var pending: [String: CFTimeInterval] = [:]
    private var display: CADisplayLink?

    init(id: UUID, trace: RunTrace, product: MeetingProduct) {
        self.id = id
        self.trace = trace
        self.product = product
        super.init()
    }

    func screen(_ stage: String) {
        guard let product, product.meetingID == id, !product.reviewing, product.deletingID == nil else { return }
        // A summary mount alone does not establish that any off-screen row
        // has appeared. Only the view's explicit visibility callbacks count.
        if stage == "notes" {
            pending["transcript"] = nil
            return
        }
        guard ["draft", "transcript", "summary", "actions"].contains(stage),
              pending[stage] == nil else { return }
        pending[stage] = CACurrentMediaTime()
        if display == nil {
            let link = CADisplayLink(target: self, selector: #selector(rendered(_:)))
            display = link
            link.add(to: .main, forMode: .common)
        }
    }

    func stopDisplay() {
        display?.invalidate()
        display = nil
        pending.removeAll()
    }

    @objc private func rendered(_ sender: CADisplayLink) {
        guard let product, product.meetingID == id, !product.reviewing, product.deletingID == nil,
              UIApplication.shared.applicationState == .active else { stopDisplay(); return }
        let presented = pending.filter { $0.value <= sender.timestamp }
        for stage in presented.keys { pending[stage] = nil }
        if pending.isEmpty { stopDisplay() }
        if presented["draft"] != nil, product.phase == .recording,
           !product.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            trace.mark(.firstVisibleDraft)
        }
        guard product.phase == .done, product.record?.revision == 0, !product.lines.isEmpty else { return }
        var changed = false
        if presented["transcript"] != nil {
            trace.mark(.finalText)
            if product.lines.contains(where: { !$0.voiceUnclear }) { trace.mark(.labelledTranscript) }
            changed = true
        }
        if !product.isPartial, !product.notesBusy, let summary = product.notesPanel,
           product.record?.originalNotes == summary, let cited = summary.citedRows, !cited.isEmpty {
            if presented["summary"] != nil,
               cited.allSatisfy({ $0 > 0 && $0 <= product.lines.count &&
                   MeetingPresentation.reviewMessage(product.lines[$0 - 1]) == nil }) {
                trace.mark(.summaryAndDecisions)
                changed = true
            }
            if presented["actions"] != nil {
                trace.mark(.actionsAndOpenItems)
                changed = true
            }
        }
        if changed { save() }
    }

    // FIFO keeps a late terminal save from racing either UI marks or deletion.
    private static let writes = DispatchQueue(label: "BuddyNotes.DeviceKit", qos: .utility)
    private static func directory(_ id: UUID) -> URL {
        let key = SHA256.hash(data: Data(("device-kit-v1/" + id.uuidString).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appending(path: "DeviceKit", directoryHint: .isDirectory)
            .appending(path: key, directoryHint: .isDirectory)
    }

    func save() {
        let report = trace.snapshot()
        let directory = Self.directory(id)
        Self.writes.async {
            do {
                let manager = FileManager.default
                var protected = directory
                try manager.createDirectory(at: protected, withIntermediateDirectories: true,
                    attributes: [.protectionKey: FileProtectionType.complete])
                var flags = URLResourceValues()
                flags.isExcludedFromBackup = true
                try protected.setResourceValues(flags)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
                try encoder.encode(JoinedAggregate(report: report))
                    .write(to: protected.appending(path: "aggregate.json"), options: [.atomic, .completeFileProtection])
            } catch {
                // Never expose an error object that might contain a sandbox path.
                print("DeviceKit aggregate could not be written.")
            }
        }
    }

    static func remove(_ id: UUID) async {
        let location = directory(id)
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            writes.async {
                defer { continuation.resume() }
                do { try FileManager.default.removeItem(at: location) }
                catch let error as CocoaError where error.code == .fileNoSuchFile {}
                catch { print("DeviceKit aggregate could not be removed.") }
            }
        }
    }
}

/// Strict field allowlist. No UUID, wall clock, sample data, paths, labels,
/// participant identifiers, original transcript, excerpts or user input.
private struct JoinedAggregate: Encodable {
    let report: RunTrace.Report
    enum Key: String, CodingKey {
        case build, revision, models, windowMS, stepMS, countMode, minCoverage, minLead
        case voiceCheckMinimumMS, competingVoiceCutoffMS, audiblePeak, marks, snapshotCount
        case stages, counts, disputes, outcome, failure
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(report.build, forKey: .build)
        try c.encode(report.revision, forKey: .revision)
        // Only the four fixed, integrity-checked local asset basenames enter this trace.
        try c.encode(report.models, forKey: .models)
        try c.encodeIfPresent(report.windowMS, forKey: .windowMS)
        try c.encodeIfPresent(report.stepMS, forKey: .stepMS)
        try c.encodeIfPresent(report.countMode, forKey: .countMode)
        try c.encodeIfPresent(report.minCoverage, forKey: .minCoverage)
        try c.encodeIfPresent(report.minLead, forKey: .minLead)
        try c.encodeIfPresent(report.voiceCheckMinimumMS, forKey: .voiceCheckMinimumMS)
        try c.encodeIfPresent(report.competingVoiceCutoffMS, forKey: .competingVoiceCutoffMS)
        try c.encode(report.audiblePeak, forKey: .audiblePeak)
        try c.encode(report.marks, forKey: .marks)
        try c.encode(report.snapshots.count, forKey: .snapshotCount)
        try c.encode(report.stages, forKey: .stages)
        try c.encodeIfPresent(report.counts, forKey: .counts)
        try c.encodeIfPresent(report.disputes, forKey: .disputes)
        try c.encodeIfPresent(report.outcome, forKey: .outcome)
        try c.encodeIfPresent(report.failure, forKey: .failure)
    }
}
#endif
