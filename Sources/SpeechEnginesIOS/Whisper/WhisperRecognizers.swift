// COMPILE-UNVERIFIED — needs the pinned whisper.cpp module, iOS SDK and a device.
#if canImport(whisper) && os(iOS)
import Foundation
import MeetingContract
import SpeechPipeline
import SpeechText
import whisper

/// One multilingual ggml Base Q5_1 context per instance. Construct off the
/// UI thread during local setup, then reuse for every rolling window.
public struct WhisperLiveRecognizer: LiveRecognizer {
    private let decoder: WhisperDecoder

    public init(assets: any ModelAssetCatalog, threads: Int = 4) throws {
        decoder = try WhisperDecoder(assets: assets, role: .liveRecognition, threads: threads)
    }

    public func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        try await decoder.recognize(samples, offsetMS: windowStartMS)
    }
}

/// Independent multilingual ggml Large v3 Turbo Q5_0 context for the
/// full, drained recording. Do not concatenate rolling-window hypotheses.
public struct WhisperFinalRecognizer: FinalRecognizer {
    private let decoder: WhisperDecoder

    public init(assets: any ModelAssetCatalog, threads: Int = 4) throws {
        decoder = try WhisperDecoder(assets: assets, role: .finalRecognition, threads: threads)
    }

    public func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        try await decoder.recognize(samples, offsetMS: startMS)
    }
}

/// The model never leaves its decoder actor. Free the context only after
/// the last call, including its synchronous C callbacks, has returned.
private final class WhisperModel {
    let handle: OpaquePointer

    // whisper.cpp's logger is process-wide. Install once, before loading
    // either model. Paths, decoded text and backend messages stay out of logs.
    private static let silenceLogs: Void = whisper_log_set({ _, _, _ in }, nil)

    init(assets: any ModelAssetCatalog, role: SpeechAsset) throws {
        guard let url = assets.url(for: role) else { throw SpeechFailure.missingAsset(role) }
        guard url.isFileURL, url.host?.isEmpty != false else { throw SpeechFailure.invalidAsset(role) }
        guard FileManager.default.fileExists(atPath: url.path) else { throw SpeechFailure.missingAsset(role) }
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isReadableKey]),
              info.isRegularFile == true, info.isReadable == true, (info.fileSize ?? 0) > 0 else {
            throw SpeechFailure.invalidAsset(role)
        }

        _ = Self.silenceLogs
        var options = whisper_context_default_params()
        #if targetEnvironment(simulator)
        options.use_gpu = false
        #else
        options.use_gpu = true
        #endif
        guard let context = url.path.withCString({ whisper_init_from_file_with_params($0, options) }) else {
            throw SpeechFailure.invalidAsset(role)
        }
        let live = role == .liveRecognition
        let expected = live ? GGML_FTYPE_MOSTLY_Q5_1 : GGML_FTYPE_MOSTLY_Q5_0
        guard whisper_is_multilingual(context) != 0,
              whisper_model_n_audio_layer(context) == (live ? 6 : 32),
              whisper_model_n_text_layer(context) == (live ? 6 : 4),
              whisper_model_n_mels(context) == (live ? 80 : 128),
              Int(whisper_model_ftype(context)) == Int(expected.rawValue) else {
            whisper_free(context)
            throw SpeechFailure.invalidAsset(role)
        }
        handle = context
    }

    deinit { whisper_free(handle) }
}

/// The cancellation handler and ggml worker callbacks can execute on
/// different threads. The only mutable field is protected by the lock.
private final class AbortFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

private actor WhisperDecoder {
    private let model: WhisperModel
    private let threads: Int32

    init(assets: any ModelAssetCatalog, role: SpeechAsset, threads: Int) throws {
        try Task.checkCancellation()
        guard let count = Int32(exactly: threads), count > 0 else { throw SpeechFailure.recognitionFailed }
        self.threads = count
        model = try WhisperModel(assets: assets, role: role)
        try Task.checkCancellation()
    }

    nonisolated func recognize(_ samples: [Float], offsetMS: Int) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        guard offsetMS >= 0, let count = Int32(exactly: samples.count) else {
            throw SpeechFailure.recognitionFailed
        }
        guard count > 0 else { return [] }
        let flag = AbortFlag()
        return try await withTaskCancellationHandler {
            try await decode(samples, count: count, offsetMS: offsetMS, flag: flag)
        } onCancel: {
            flag.cancel()
        }
    }

    // No suspension between entering whisper_full and copying all results.
    // The caller supplies mono Float32 PCM at 16 kHz, including the real tail.
    private func decode(_ samples: [Float], count: Int32, offsetMS: Int,
                        flag: AbortFlag) throws -> [RecognizedToken] {
        try Task.checkCancellation()
        let context = model.handle
        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = threads
        params.greedy.best_of = 1
        params.temperature = 0
        params.temperature_inc = 0
        params.translate = false
        params.detect_language = false  // "auto" below detects and continues transcription.
        params.no_context = true
        params.no_timestamps = false
        params.token_timestamps = true
        params.suppress_nst = true
        params.print_progress = false
        params.print_realtime = false
        params.print_special = false
        params.print_timestamps = false
        params.offset_ms = 0
        params.abort_callback = { pointer in
            guard let pointer else { return true }
            return Unmanaged<AbortFlag>.fromOpaque(pointer).takeUnretainedValue().isCancelled
        }
        params.abort_callback_user_data = Unmanaged.passUnretained(flag).toOpaque()
        let status = withExtendedLifetime(flag) {
            "auto".withCString { language in
                params.language = language
                return samples.withUnsafeBufferPointer { buffer in
                    whisper_full(context, params, buffer.baseAddress, count)
                }
            }
        }
        try Task.checkCancellation()
        guard status == 0 else { throw SpeechFailure.recognitionFailed }

        var result: [RecognizedToken] = []
        for segment in 0..<whisper_full_n_segments(context) {
            try Task.checkCancellation()
            do {
                result += try words(in: segment, offsetMS: offsetMS, durationMS: samples.count / 16)
            } catch {
                try Task.checkCancellation()
                // Only salvage complete segments copied from a successful
                // native pass. FinalPass marks this prefix uncertain.
                guard !result.isEmpty else { throw error }
                throw PartialRecognitionFailure(tokens: result)
            }
        }
        try Task.checkCancellation()
        return result
    }

    private func words(in segment: Int32, offsetMS: Int, durationMS: Int) throws -> [RecognizedToken] {
        let context = model.handle
        let eot = whisper_token_eot(context)
        var pieces: [WhisperTokenMerger.BytePiece] = []
        for index in 0..<whisper_full_n_tokens(context, segment) {
            let token = whisper_full_get_token_data(context, segment, index)
            // EOT and higher IDs are controls, including language,
            // no-speech and timestamp tokens. Do not filter by spelling.
            guard token.id >= 0, token.id < eot else { continue }
            guard let text = whisper_full_get_token_text(context, segment, index) else {
                throw SpeechFailure.recognitionFailed
            }
            let bytes = Array(UnsafeRawBufferPointer(start: text, count: strlen(text)))
            pieces.append((bytes, token.t0, token.t1, false))
        }
        return try WhisperTokenMerger.mergeBytes(
            pieces, segmentT0: whisper_full_get_segment_t0(context, segment),
            segmentT1: whisper_full_get_segment_t1(context, segment),
            offsetMS: offsetMS, durationMS: durationMS
        )
    }
}
#endif
