// Requires the sherpa-onnx v2.0.4 C API and device SDK.
// See DeviceKit/models-sherpa.md for the local SherpaOnnx Clang module.
#if canImport(SherpaOnnx) && os(iOS)
import Foundation
import MeetingContract
import SherpaOnnx
import SpeakerAttribution
import SpeechPipeline

public struct SherpaDiarizationSettings: Sendable, Codable, Equatable {
    public let clusteringThreshold: Float
    public let minDurationOnSeconds: Float
    public let minDurationOffSeconds: Float
    public let windowShiftRatio: Float
    public let minActiveRatio: Float
    /// Provenance only. The segmentation ONNX metadata fixes the window size.
    public let modelWindowSamples: Int?

    public init(clusteringThreshold: Float = 0.5, minDurationOnSeconds: Float = 0.3,
                minDurationOffSeconds: Float = 0.5, windowShiftRatio: Float = 0.1,
                minActiveRatio: Float = 0.2, modelWindowSamples: Int? = nil) {
        self.clusteringThreshold = clusteringThreshold
        self.minDurationOnSeconds = minDurationOnSeconds
        self.minDurationOffSeconds = minDurationOffSeconds
        self.windowShiftRatio = windowShiftRatio
        self.minActiveRatio = minActiveRatio
        self.modelWindowSamples = modelWindowSamples
    }

    fileprivate func validate() throws {
        guard clusteringThreshold.isFinite, clusteringThreshold > 0,
              minDurationOnSeconds.isFinite, minDurationOnSeconds >= 0,
              minDurationOffSeconds.isFinite, minDurationOffSeconds >= 0,
              windowShiftRatio > 0, windowShiftRatio <= 1,
              (0...1).contains(minActiveRatio), (modelWindowSamples ?? 1) > 0
        else { throw SpeechFailure.attributionFailed }
    }
}

/// A-only run evidence. No paths, samples, local labels, words or vectors.
public struct SherpaRunTrace: Sendable, Codable {
    public let runtimeVersion: String
    public let settings: SherpaDiarizationSettings
    public let mode: SpeakerCountMode
    public let sampleCount: Int
    public fileprivate(set) var segmentCount = 0
    public fileprivate(set) var invalidCount = 0
    public fileprivate(set) var clampedCount = 0
    public fileprivate(set) var completed = false
}

private func localPath(_ asset: SpeechAsset, in assets: any ModelAssetCatalog) throws -> String {
    guard let url = assets.url(for: asset) else { throw SpeechFailure.missingAsset(asset) }
    guard url.isFileURL, url.host?.isEmpty != false, !url.path.utf8.contains(0),
          let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey]),
          info.isRegularFile == true, info.isReadable == true, (info.fileSize ?? 0) > 0
    else { throw SpeechFailure.invalidAsset(asset) }
    return url.path
}

// Owned by one actor. Neither the pointer nor its destruction crosses an
// isolation boundary. C constructors copy config strings during the call.
private final class NativeHandle {
    let pointer: OpaquePointer
    let destroy: (OpaquePointer) -> Void

    init(_ pointer: OpaquePointer, destroy: @escaping (OpaquePointer) -> Void) {
        self.pointer = pointer
        self.destroy = destroy
    }

    deinit { destroy(pointer) }
}

/// Prepare once off the UI thread. Each non-suspending actor call owns an
/// independent full-recording stream. Only the clustering config changes.
public actor SherpaSpeakerDiarizer: SpeakerDiarizer {
    private let engine: NativeHandle
    private let progress: InferenceProgress?
    public let settings: SherpaDiarizationSettings
    public private(set) var lastTrace: SherpaRunTrace?

    public init(assets: any ModelAssetCatalog, settings: SherpaDiarizationSettings = .init(),
                progress: InferenceProgress? = nil) throws {
        self.progress = progress
        try settings.validate()
        let segmentation = try localPath(.segmentation, in: assets)
        let embedding = try localPath(.embedding, in: assets)
        let pointer = segmentation.withCString { model in
            embedding.withCString { voice in
                "cpu".withCString { provider in
                    var config = SherpaOnnxOfflineSpeakerDiarizationConfig()
                    config.segmentation.pyannote.model = model
                    config.segmentation.pyannote.window_shift_ratio = settings.windowShiftRatio
                    config.segmentation.num_threads = 1
                    config.segmentation.provider = provider
                    config.embedding.model = voice
                    config.embedding.num_threads = 1
                    config.embedding.provider = provider
                    config.clustering.num_clusters = -1
                    config.clustering.threshold = settings.clusteringThreshold
                    config.min_duration_on = settings.minDurationOnSeconds
                    config.min_duration_off = settings.minDurationOffSeconds
                    return SherpaOnnxCreateOfflineSpeakerDiarization(&config)
                }
            }
        }
        guard let pointer else { throw SpeechFailure.attributionFailed }
        let handle = NativeHandle(pointer) { SherpaOnnxDestroyOfflineSpeakerDiarization($0) }
        guard SherpaOnnxOfflineSpeakerDiarizationGetSampleRate(handle.pointer) == 16_000
        else { throw SpeechFailure.invalidAsset(.segmentation) }
        self.engine = handle
        self.settings = settings
    }

    public func diarize(samples: [Float], mode: SpeakerCountMode) async throws -> [DiarizationSegment] {
        try run(samples, mode: mode, regroup: nil)
    }

    /// Sherpa 2.0.4 permits changing clustering on a populated stream.
    /// The second pass still performs inference. Keep the native model,
    /// input allocation and validation only once, and release the first
    /// result before attempting the alternate. No state is shared between calls.
    typealias Alternate = (threshold: Float, accepts: @Sendable (Int) -> Bool)
    typealias Regroup = @Sendable ([DiarizationSegment]) -> Alternate?

    func automatic(samples: [Float], regroup: @escaping Regroup) async throws -> [DiarizationSegment] {
        try run(samples, mode: .automatic, regroup: regroup)
    }

    private func run(_ samples: [Float], mode: SpeakerCountMode,
                     regroup: Regroup?) throws -> [DiarizationSegment] {
        var trace = SherpaRunTrace(runtimeVersion: String(cString: SherpaOnnxGetVersionStr()),
                                   settings: settings, mode: mode, sampleCount: samples.count)
        defer { lastTrace = trace }
        try Task.checkCancellation()
        var config = SherpaOnnxOfflineSpeakerDiarizationConfig()
        config.clustering.threshold = settings.clusteringThreshold
        switch mode {
        case .automatic:
            config.clustering.num_clusters = -1
        case .knownDiagnostic(let n):
            guard n > 0, let count = Int32(exactly: n) else { throw SpeechFailure.attributionFailed }
            config.clustering.num_clusters = count
        }
        guard !samples.isEmpty else {
            trace.completed = true
            return []
        }
        guard let count = Int32(exactly: samples.count),
              samples.allSatisfy({ $0.isFinite && abs($0) <= 1 })
        else { throw SpeechFailure.attributionFailed }

        let sd = engine.pointer
        SherpaOnnxOfflineSpeakerDiarizationSetConfig(sd, &config)
        guard let stream = SherpaOnnxOfflineSpeakerDiarizationCreateOfflineStream(sd)
        else { throw SpeechFailure.attributionFailed }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        // Explicit stream overrides also preserve deliberate zero durations.
        SherpaOnnxOfflineStreamSetOption(stream, "min_duration_on", String(settings.minDurationOnSeconds))
        SherpaOnnxOfflineStreamSetOption(stream, "min_duration_off", String(settings.minDurationOffSeconds))
        SherpaOnnxOfflineStreamSetOption(stream, "window_shift_ratio", String(settings.windowShiftRatio))
        SherpaOnnxOfflineStreamSetOption(stream, "min_active_ratio", String(settings.minActiveRatio))
        try Task.checkCancellation()
        samples.withUnsafeBufferPointer {
            SherpaOnnxAcceptWaveformOffline(stream, 16_000, $0.baseAddress, count)
        }
        func pass(_ progress: InferenceProgress?, _ trace: inout SherpaRunTrace) throws -> [DiarizationSegment] {
            // The C API invokes these callbacks synchronously. A cancelled owner
            // still waits for the decoder to drain before releasing the stream.
            try Task.checkCancellation()
            let response = withExtendedLifetime(progress) {
                guard let progress else { return SherpaOnnxOfflineSpeakerDiarizationProcessStream(sd, stream) }
                return SherpaOnnxOfflineSpeakerDiarizationProcessStreamWithCallback(sd, stream, { done, total, raw in
                    guard let raw else { return 0 }
                    Unmanaged<InferenceProgress>.fromOpaque(raw).takeUnretainedValue().separated(done, of: total)
                    return 0
                }, Unmanaged.passUnretained(progress).toOpaque())
            }
            guard let result = response else { throw SpeechFailure.attributionFailed }
            defer { SherpaOnnxOfflineSpeakerDiarizationDestroyResult(result) }
            try Task.checkCancellation()
            let size = Int(SherpaOnnxOfflineSpeakerDiarizationResultGetNumSegments(result))
            guard size >= 0 else { throw SpeechFailure.attributionFailed }
            if size == 0 {
                trace.completed = true
                return []
            }
            guard let rows = SherpaOnnxOfflineSpeakerDiarizationResultSortByStartTime(result)
            else { throw SpeechFailure.attributionFailed }
            defer { SherpaOnnxOfflineSpeakerDiarizationDestroySegment(rows) }
            let converted = DiarizationConversion(rawSegments: UnsafeBufferPointer(start: rows, count: size).map {
                (Double($0.start), Double($0.end), Int($0.speaker))
            }, captureDurationMS: samples.count / 16)
            trace.segmentCount = converted.segments.count
            trace.invalidCount = converted.invalidCount
            trace.clampedCount = converted.clampedCount
            guard !converted.segments.isEmpty else { throw SpeechFailure.attributionFailed }
            try Task.checkCancellation()
            trace.completed = true
            return converted.segments
        }
        let first = try pass(progress, &trace)
        let decision = regroup?(first)
        try Task.checkCancellation()
        guard let (threshold, accept) = decision, threshold.isFinite, threshold > 0,
              threshold != settings.clusteringThreshold else { return first }
        let other = SherpaDiarizationSettings(clusteringThreshold: threshold,
            minDurationOnSeconds: settings.minDurationOnSeconds, minDurationOffSeconds: settings.minDurationOffSeconds,
            windowShiftRatio: settings.windowShiftRatio, minActiveRatio: settings.minActiveRatio,
            modelWindowSamples: settings.modelWindowSamples)
        var alternate = SherpaRunTrace(runtimeVersion:trace.runtimeVersion, settings:other,
                                       mode:mode, sampleCount:samples.count)
        config.clustering.threshold = threshold
        SherpaOnnxOfflineSpeakerDiarizationSetConfig(sd, &config)
        progress?.report(.refining)
        let refining = progress.map { target in
            InferenceProgress { target.report(.refining,percent:$0.percent) }
        }
        let candidate = try? pass(refining, &alternate)
        try Task.checkCancellation()
        if let candidate, !candidate.isEmpty, accept(Set(candidate.map(\.localSpeaker)).count) {
            trace = alternate
            return candidate
        }
        return first
    }
}

/// Optional separate extractor. Keep its return value ephemeral and inside A.
/// Nil means no eligible evidence. Never substitute another person's audio.
public actor SherpaVoiceEmbedder {
    private let extractor: NativeHandle
    private let thresholds: CoverageThresholds

    public init(assets: any ModelAssetCatalog, thresholds: CoverageThresholds) throws {
        guard thresholds.effectiveVoiceMinimumMS > 0 else { throw SpeechFailure.attributionFailed }
        let path = try localPath(.embedding, in: assets)
        let pointer = path.withCString { model in
            "cpu".withCString { provider in
                var config = SherpaOnnxSpeakerEmbeddingExtractorConfig()
                config.model = model
                config.num_threads = 1
                config.provider = provider
                return SherpaOnnxCreateSpeakerEmbeddingExtractor(&config)
            }
        }
        guard let pointer else { throw SpeechFailure.invalidAsset(.embedding) }
        extractor = NativeHandle(pointer) { SherpaOnnxDestroySpeakerEmbeddingExtractor($0) }
        self.thresholds = thresholds
    }

    public func embedding(samples: [Float], spanMS: Range<Int>, localSpeaker: String,
                          segments: [DiarizationSegment]) throws -> [Float]? {
        try Task.checkCancellation()
        guard let range = thresholds.cleanVoiceSamples(spanMS: spanMS, localSpeaker: localSpeaker,
                                                        segments: segments, sampleCount: samples.count)
        else { return nil }
        guard let count = Int32(exactly: range.count),
              samples[range].allSatisfy({ $0.isFinite && abs($0) <= 1 })
        else { throw SpeechFailure.attributionFailed }
        let model = extractor.pointer
        guard let stream = SherpaOnnxSpeakerEmbeddingExtractorCreateStream(model)
        else { throw SpeechFailure.attributionFailed }
        defer { SherpaOnnxDestroyOnlineStream(stream) }
        samples[range].withUnsafeBufferPointer {
            SherpaOnnxOnlineStreamAcceptWaveform(stream, 16_000, $0.baseAddress, count)
        }
        SherpaOnnxOnlineStreamInputFinished(stream)
        guard SherpaOnnxSpeakerEmbeddingExtractorIsReady(model, stream) != 0 else { return nil }
        try Task.checkCancellation()
        let dim = Int(SherpaOnnxSpeakerEmbeddingExtractorDim(model))
        guard dim > 0, let vector = SherpaOnnxSpeakerEmbeddingExtractorComputeEmbedding(model, stream)
        else { throw SpeechFailure.attributionFailed }
        defer { SherpaOnnxSpeakerEmbeddingExtractorDestroyEmbedding(vector) }
        try Task.checkCancellation()
        let values = UnsafeBufferPointer(start: vector, count: dim)
        guard values.allSatisfy({ $0.isFinite }), values.contains(where: { $0 != 0 })
        else { return nil }
        return Array(values)
    }
}
#endif
