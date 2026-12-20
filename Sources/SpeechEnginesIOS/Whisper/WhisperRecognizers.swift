import Foundation
import MeetingContract
import SpeechPipeline

/// A conservative check for a very uncertain short utterance, when the file
/// has little other context. English Turbo only. This is a review signal,
/// never a probability of correctness or a reason to discard a word.
struct ShortUtteranceQuality {
    private var logSum: Float = 0
    private var pieces = 0

    mutating func add(logProbability: Float, count: Int) {
        guard count > 0 else { return }
        logSum += logProbability
        pieces += count
    }

    func requiresReview(frames: Int, wholeClip: Bool, english: Bool) -> Bool {
        guard wholeClip, english, (1...480_000).contains(frames), pieces >= 6 else { return false }
        return !logSum.isFinite || logSum / Float(pieces) < -0.60
    }
}

#if canImport(whisper) && os(iOS)
import SpeechText
import whisper

/// One multilingual ggml Base Q5_1 context per instance. Construct off the
/// UI thread during local setup, then reuse for every rolling window.
public struct WhisperLiveRecognizer: LiveRecognizer {
    private let decoder: WhisperDecoder
    private var language: WhisperLanguage = .automatic

    public init(assets: any ModelAssetCatalog, threads: Int = 4) throws {
        decoder = try WhisperDecoder(assets: assets, role: .liveRecognition, threads: threads)
    }

    public func configured(for language: WhisperLanguage) -> Self {
        var copy = self
        copy.language = language
        return copy
    }

    public func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        try await decoder.preview(samples, offsetMS: windowStartMS, language: language)
    }
}

/// Independent multilingual ggml Large v3 Turbo Q5_0 context for the
/// full, drained recording. Do not concatenate rolling-window hypotheses.
public struct WhisperFinalRecognizer: FinalRecognizer, LiveRecognizer {
    private let decoder: WhisperDecoder
    private let progress: InferenceProgress?
    private let sections: SessionInference.Section?
    private var language: WhisperLanguage = .automatic

    public init(assets: any ModelAssetCatalog, threads: Int = 4, progress: InferenceProgress? = nil,
                sections: SessionInference.Section? = nil) throws {
        self.progress = progress
        self.sections = sections
        decoder = try WhisperDecoder(assets: assets, role: .finalRecognition, threads: threads)
    }

    public func configured(for language: WhisperLanguage) -> Self {
        var copy = self
        copy.language = language
        return copy
    }

    public func recognize(samples: [Float], windowStartMS: Int) async throws -> [RecognizedToken] {
        try await decoder.preview(samples, offsetMS: windowStartMS, language: language)
    }

    public func recognize(samples: [Float], startMS: Int) async throws -> [RecognizedToken] {
        let words: [RecognizedToken]
        do {
            words = try await HindiRecognition.finish(samples, offsetMS: startMS, language: language,
                                                       sections: sections,
                                                       probe: { try await decoder.detectLanguage($0) }) {
                pcm, offset, mode, checkGap in
                try await decoder.recognize(pcm, offsetMS: offset, language: mode, checkGap: checkGap,
                                            mixedRetry: language == .hinglish && mode == .automatic,
                                            progress: progress, sampleCount: samples.count)
            }
        } catch let failure as PartialRecognitionFailure {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue else {
                throw failure
            }
            let secondary = progress.map { target in
                InferenceProgress { target.report(.rechecking, percent: $0.percent) }
            }
            words = try await UnlocatedSpeechRecovery.recover(failure, samples:samples, offsetMS:startMS,
                                                                 language:language) { pcm, offset, mode, checkGap in
                guard ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
                else { throw failure }
                secondary?.report(.transcribing)
                return try await decoder.recognize(pcm, offsetMS:offset, language:mode, checkGap:checkGap,
                                                   progress:secondary, sampleCount:samples.count)
            }
        }
        // Inspect the joined result, including any short repair passes.
        // A legitimate spoken passage anywhere keeps the full transcript.
        return RepetitionRecovery.musicMarkersOnly(words, durationMS:samples.count / 16) ? [] : words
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
    let progress: InferenceProgress?
    let range: Range<Int>
    let sampleCount: Int

    init(progress: InferenceProgress?, range: Range<Int>, sampleCount: Int) {
        self.progress = progress
        self.range = range
        self.sampleCount = sampleCount
    }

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

    // Share the existing model and actor. A failed optional measurement
    // reverts to ordinary transcription. Never allocate a second model.
    func detectLanguage(_ samples: ArraySlice<Float>) throws -> LongFormRecognition.LanguageEvidence? {
        try Task.checkCancellation()
        let context = model.handle
        let count = Int(whisper_lang_max_id()) + 1
        guard count > 0, samples.count == 30 * 16_000 else { return nil }
        let status = samples.withUnsafeBufferPointer {
            whisper_pcm_to_mel(context, $0.baseAddress, Int32($0.count), threads)
        }
        try Task.checkCancellation()
        guard status == 0 else { return nil }
        var probabilities = [Float](repeating: 0, count: count)
        let id = probabilities.withUnsafeMutableBufferPointer {
            whisper_lang_auto_detect(context, 0, threads, $0.baseAddress)
        }
        try Task.checkCancellation()
        guard probabilities.indices.contains(Int(id)) else { return nil }
        return .init(id: id, confidence: probabilities[Int(id)])
    }

    nonisolated func preview(_ samples: [Float], offsetMS: Int,
                             language: WhisperLanguage) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        if language.usesHindiDecoder {
            guard HindiRecognition.audible(samples[...]),
                  try !HindiRecognition(samples[...], language: language).stationaryNoise else { return [] }
        }
        do {
            let words = try await recognize(samples[...], offsetMS: offsetMS, language: language)
            if language.usesHindiDecoder { return HindiRecognition.repeated(words) ? [] : words }
            return RepetitionRecovery.invalidRuns(in: words).isEmpty ? words : []
        } catch is HindiRecognition.Repetition {
            // An empty update keeps the previous caption. Never retry a draft.
            return []
        }
    }

    nonisolated func recognize(_ samples: ArraySlice<Float>, offsetMS: Int, language: WhisperLanguage,
                               checkGap: Bool = false, mixedRetry: Bool = false,
                               progress: InferenceProgress? = nil, sampleCount: Int = 0) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        guard offsetMS >= 0, let count = Int32(exactly: samples.count) else {
            throw SpeechFailure.recognitionFailed
        }
        // Fully silent files and muted previews can otherwise produce long
        // invented loops, especially when a language hint is supplied.
        guard count > 0, HindiRecognition.audible(samples) else { return [] }
        let flag = AbortFlag(progress: progress, range: samples.indices, sampleCount: sampleCount)
        return try await withTaskCancellationHandler {
            try await decode(samples, count: count, offsetMS: offsetMS, flag: flag, language: language, checkGap: checkGap, mixedRetry: mixedRetry)
        } onCancel: {
            flag.cancel()
        }
    }

    // No suspension between entering whisper_full and copying all results.
    // The caller supplies mono Float32 PCM at 16 kHz, including the real tail.
    private func decode(_ samples: ArraySlice<Float>, count: Int32, offsetMS: Int,
                        flag: AbortFlag, language: WhisperLanguage, checkGap: Bool, mixedRetry: Bool) throws -> [RecognizedToken] {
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
        // Catch a cancellation that arrived while computing features, before
        // asking the native engine to start another expensive encoder call.
        params.encoder_begin_callback_user_data = params.abort_callback_user_data
        params.encoder_begin_callback = { _, _, pointer in
            guard let pointer else { return false }
            return !Unmanaged<AbortFlag>.fromOpaque(pointer).takeUnretainedValue().isCancelled
        }
        if flag.progress != nil {
            params.progress_callback_user_data = params.abort_callback_user_data
            params.progress_callback = { _, _, percent, pointer in
                guard let pointer else { return }
                let flag = Unmanaged<AbortFlag>.fromOpaque(pointer).takeUnretainedValue()
                if !flag.isCancelled {
                    flag.progress?.transcribed(Int(percent), range: flag.range, sampleCount: flag.sampleCount)
                }
            }
        }
        if language.usesHindiDecoder || mixedRetry {
            // Inspect generated IDs only. Do not modify the model's logits.
            params.logits_filter_callback = { _, _, tokens, count, _, pointer in
                guard let tokens, let pointer else { return }
                if HindiRecognition.loopingTail(Int(count), token: { tokens[$0].id }) {
                    Unmanaged<AbortFlag>.fromOpaque(pointer).takeUnretainedValue().cancel()
                }
            }
            params.logits_filter_callback_user_data = params.abort_callback_user_data
        }
        // Keep both strings alive for the complete synchronous native call.
        let status = withExtendedLifetime(flag) {
            language.decoderCode.withCString { code in
                params.language = code
                func run(_ prompt: UnsafePointer<CChar>?) -> Int32 {
                    params.initial_prompt = prompt
                    params.carry_initial_prompt = prompt != nil
                    return samples.withUnsafeBufferPointer { buffer in
                        whisper_full(context, params, buffer.baseAddress, count)
                    }
                }
                if let prompt = language.stylePrompt { return prompt.withCString { run($0) } }
                return run(nil)
            }
        }
        try Task.checkCancellation()
        if flag.isCancelled { throw HindiRecognition.Repetition() }
        guard status == 0 else { throw SpeechFailure.recognitionFailed }

        if mixedRetry {
            let detected = whisper_full_lang_id(context)
            guard detected == whisper_lang_id("en") || detected == whisper_lang_id("hi") else {
                throw SpeechFailure.recognitionFailed
            }
        }
        let wholeClip = flag.sampleCount == samples.count && !checkGap && !mixedRetry && !language.usesHindiDecoder
        var quality = ShortUtteranceQuality()
        var result: [RecognizedToken] = []
        for segment in 0..<whisper_full_n_segments(context) {
            try Task.checkCancellation()
            do {
                let next = try words(in: segment, offsetMS: offsetMS, durationMS: samples.count / 16,
                                     checkGap: checkGap, anchoredRetry: language == .automatic || language == .english,
                                     quality: &quality)
                if (language.usesHindiDecoder || mixedRetry) && !next.isEmpty {
                    let start = whisper_full_get_segment_t0(context, segment)
                    let end = whisper_full_get_segment_t1(context, segment)
                    guard start >= 0, end > start, end <= samples.count / 160 + 100 else {
                        if language == .hinglish, !checkGap, flag.sampleCount > 0, result.isEmpty {
                            throw HindiRecognition.InvalidClock()
                        }
                        throw SpeechFailure.recognitionFailed
                    }
                }
                result += next
            } catch {
                try Task.checkCancellation()
                // Only salvage complete segments copied from a successful
                // native pass. FinalPass marks this prefix uncertain.
                guard !result.isEmpty else { throw error }
                throw PartialRecognitionFailure(tokens: result)
            }
        }
        try Task.checkCancellation()
        if quality.requiresReview(frames: samples.count, wholeClip: wholeClip,
                                  english: whisper_full_lang_id(context) == whisper_lang_id("en")) {
            for i in result.indices { result[i].uncertainWording = true }
        }
        return result
    }

    private func words(in segment: Int32, offsetMS: Int, durationMS: Int, checkGap: Bool,
                       anchoredRetry: Bool, quality: inout ShortUtteranceQuality) throws -> [RecognizedToken] {
        let context = model.handle
        let eot = whisper_token_eot(context)
        var pieces: [WhisperTokenMerger.BytePiece] = []
        var logProbability: Float = 0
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
            logProbability += token.plog
        }
        quality.add(logProbability: logProbability, count: pieces.count)
        var merged = try WhisperTokenMerger.mergeBytes(
            pieces, segmentT0: whisper_full_get_segment_t0(context, segment),
            segmentT1: whisper_full_get_segment_t1(context, segment),
            offsetMS: offsetMS, durationMS: durationMS
        )
        if checkGap {
            let confident = !pieces.isEmpty && logProbability / Float(pieces.count) >= -0.5 &&
                whisper_full_get_segment_no_speech_prob(context, segment) < 0.6
            if !confident {
                // Hindi gap fills keep the entire read. An anchored retry
                // also decodes surrounding context, most of which is discarded.
                // Reject weak words in both anchors and the replacement.
                guard anchoredRetry, !merged.isEmpty else { throw SpeechFailure.recognitionFailed }
                for i in merged.indices { merged[i].uncertainWording = true }
            }
        }
        return merged
    }
}
#endif

/// Window boundaries are on the source PCM clock. No samples are concatenated,
/// moved, padded or normalized. The original recording still drives speakers.
struct HindiRecognition {
    // Analyze one minute plus a lookahead for a break. Revisit only the
    // last incomplete window. Auxiliary storage never grows with a meeting.
    static let minute = 60 * 16_000
    static let analysisLimit = minute + 12 * 16_000
    private static let frame = 320 // 20 ms, mono 16 kHz
    private let levels: [Float]
    private let floor: Float
    private let high: Float
    private let count: Int
    let dense: Bool

    static func audible(_ samples: ArraySlice<Float>) -> Bool {
        samples.contains { abs($0) > 0.000_05 }
    }

    init(_ samples: ArraySlice<Float>, language: WhisperLanguage) throws {
        var energy = [Float]()
        energy.reserveCapacity(samples.count / Self.frame)
        for start in stride(from: samples.startIndex, to: samples.endIndex - Self.frame + 1, by: Self.frame) {
            if energy.count.isMultiple(of: 128) { try Task.checkCancellation() }
            var sum: Float = 0
            for i in start..<(start + Self.frame) { sum += samples[i] * samples[i] }
            guard sum.isFinite else { throw SpeechFailure.recognitionFailed }
            energy.append((sum / Float(Self.frame)).squareRoot())
        }
        levels = energy
        count = samples.count
        let ordered = energy.sorted()
        floor = ordered.isEmpty ? 0 : ordered[ordered.count / 10]
        high = ordered.isEmpty ? 0 : ordered[ordered.count * 9 / 10]
        // Very little pause time raises the lower decile relative to voiced audio.
        dense = language == .hindi || floor > high / 8
    }

    /// Only suppress sustained low, nearly invariant sound. A single clear
    /// peak or changing level keeps the recording eligible, even if quiet.
    var stationaryNoise: Bool {
        levels.count >= 50 && high < 0.02 && high <= floor * 1.2 && (levels.max() ?? 0) <= high * 1.6
    }

    /// The pinned decoder generates at most 220 tokens per step. Fast Hindi
    /// can hit this within one 30 s context. Give it shorter independent turns.
    /// Ordinary mixed speech keeps its longer context. Bound retries to a minute.
    var windows: [Range<Int>] {
        let limit = (dense ? 9 : 60) * 50
        let tail = (dense ? 4 : 12) * 50
        var lower = 0, result = [Range<Int>]()
        while levels.count - lower > limit {
            let end = min(lower + limit, levels.count - tail)
            let start = min(end - 50, lower + limit * 2 / 3)
            let cut = valley(start...end)
            result.append(lower * Self.frame..<cut * Self.frame)
            lower = cut
        }
        if lower * Self.frame < count { result.append(lower * Self.frame..<count) }
        return result
    }

    private func valley(_ range: ClosedRange<Int>) -> Int {
        var score = Float.greatestFiniteMagnitude, best = range.lowerBound
        for i in range {
            let cost = levels[i-5...i+5].reduce(0, +) + 0.2 * levels[i-12...i+12].reduce(0, +)
            if cost < score { score = cost; best = i }
        }
        return best
    }

    func split(_ window: Range<Int>, invalidClock: Bool = false) -> [Range<Int>] {
        // A mixed-language segment can run past the original audio.
        // In that case keep the single retry, but allow a real pause
        // to separate two independently timed spans of at least 4 s.
        guard dense || invalidClock,
              window.count >= (dense ? 4 : 12) * 16_000 else { return [window] }
        let center = (window.lowerBound + window.count / 2) / Self.frame
        let radius = window.count / Self.frame / 6
        let boundary = valley((center - radius)...(center + radius))
        if !dense {
            guard high > 0, let peak = levels[boundary-5...boundary+5].max(),
                  peak <= high / 20 else { return [window] }
        }
        let cut = boundary * Self.frame
        return [window.lowerBound..<cut, cut..<window.upperBound]
    }

    /// Check only quiet, modulated audio missed between existing words. The
    /// strongest part must clear the background but stay below the loud voice.
    func gaps(_ tokens: [RecognizedToken], offsetMS: Int) -> [(before: Int, samples: Range<Int>)] {
        guard !dense, high > floor * 6, tokens.count >= 5,
              tokens.allSatisfy({ $0.startMS != nil && $0.endMS != nil && !Self.hasHindi($0) }) else { return [] }
        var found = [(before: Int, samples: Range<Int>)]()
        var priorEnd = offsetMS
        for i in tokens.indices {
            let word = tokens[i]
            defer { priorEnd = max(priorEnd, word.endMS ?? 0) }
            // A later word with coarse segment timing may start earlier.
            guard i > 0, let next = word.startMS, priorEnd > offsetMS, next <= offsetMS + count / 16,
                  next > priorEnd, (2_000...6_000).contains(next - priorEnd),
                  tokens[i...].allSatisfy({ ($0.startMS ?? 0) >= next }) else { continue }
            let interval = ((priorEnd - offsetMS) * 16)..<((next - offsetMS) * 16)
            let band = levels[interval.lowerBound / Self.frame..<interval.upperBound / Self.frame]
            let ordered = band.sorted()
            let low = ordered[band.count / 10], peak = ordered[band.count * 9 / 10]
            guard peak > max(0.001, floor * 1.8, low * 1.7), peak < high * 0.55 else { continue }
            found.append((i, interval))
        }
        // Two longest islands at most. Insert from the back to keep indices stable.
        return found.sorted { $0.samples.count > $1.samples.count }.prefix(2)
            .map { ($0.before, trimForeground($0.samples)) }.sorted { $0.before > $1.before }
    }

    /// Token timing may leave the end of the previous loud word in the gap.
    /// If a clear pause follows it, keep 240 ms of lead-in to the quiet voice.
    private func trimForeground(_ span: Range<Int>) -> Range<Int> {
        let band = levels[span.lowerBound / Self.frame..<span.upperBound / Self.frame].prefix(50)
        guard band.prefix(10).contains(where: { $0 > high * 0.55 }) else { return span }
        var quiet = 0
        for i in band.indices {
            if band[i] > max(0.001, floor * 1.6) {
                let start = (i - 12) * Self.frame
                if quiet >= 20, span.upperBound - start >= 2 * 16_000 { return start..<span.upperBound }
                quiet = 0
            } else { quiet += 1 }
        }
        return span
    }

    static func hasHindi(_ word: RecognizedToken) -> Bool {
        word.text.unicodeScalars.contains { (0x900...0x97f).contains($0.value) && $0.properties.isAlphabetic }
    }

    static func repeated(_ tokens: [RecognizedToken]) -> Bool {
        guard tokens.count >= 5 else { return false }
        let words = tokens.map { $0.text.lowercased().filter { $0.isLetter || $0.isNumber } }
        for width in 1...min(10, words.count / 3) {
            let threshold = width == 1 ? 4 : width == 2 ? 6 : width * 2
            var matches = 0
            for i in width..<words.count {
                matches = words[i] == words[i-width] ? matches + 1 : 0
                if matches >= threshold { return true }
            }
        }
        return false
    }

    /// A token loop can reach the native text limit before a UTF-8 scalar
    /// finishes. Stop it before generating hundreds of additional pieces.
    static func loopingTail(_ n: Int, token: (Int) -> Int32) -> Bool {
        guard n >= 32, n.isMultiple(of: 4) else { return false }
        for width in 1...min(n / 4, 20) where token(n-1) == token(n-1-width) {
            let first = n - max(32, width * 4)
            if (first..<(n - width)).allSatisfy({ token($0) == token($0 + width) }) { return true }
        }
        return false
    }
}

extension HindiRecognition {
    struct Repetition: Error {}
    struct InvalidClock: Error {}
    typealias Decode = @Sendable (ArraySlice<Float>, Int, WhisperLanguage, Bool) async throws -> [RecognizedToken]

    /// Never interpret a cancelled operation or a setup failure as a bad decode.
    private static func checkRecoverable(_ error: Error) throws {
        try Task.checkCancellation()
        guard error is Repetition || error is InvalidClock || error is PartialRecognitionFailure ||
              (error as? SpeechFailure) == .recognitionFailed else { throw error }
    }

    static func finish(_ samples: [Float], offsetMS: Int, language: WhisperLanguage,
                       sections: SessionInference.Section? = nil, probe: LongFormRecognition.Probe? = nil,
                       decode: Decode) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        if LongFormRecognition.isNeeded(sampleCount: samples.count, language: language) {
            return try await LongFormRecognition.finish(samples, offsetMS: offsetMS, language: language,
                                                        probe: probe, sections: sections, decode: decode)
        }
        if let split = try await LongFormRecognition.openingSplit(samples[...], language: language, probe: probe) {
            let whole = (samples.count + 15) / 16 * 16
            return try await LongFormRecognition.finish(samples, offsetMS: offsetMS, language: language,
                                                        limit: whole, firstSplit: split, sections: sections, decode: decode)
        }
        guard language.usesHindiDecoder else {
            let full: [RecognizedToken]
            do { full = try await decode(samples[...], offsetMS, language, false) }
            catch let failure as PartialRecognitionFailure {
                // A native failure is already incomplete. Keep the valid
                // prefix, never present a decoder loop as transcribed words.
                try Task.checkCancellation()
                guard let loop = RepetitionRecovery.invalidRuns(in: failure.tokens).first else { throw failure }
                if loop.lowerBound == 0 { throw SpeechFailure.recognitionFailed }
                throw PartialRecognitionFailure(tokens: Array(failure.tokens.prefix(loop.lowerBound)))
            }
            return try await RepetitionRecovery.recover(full, samples: samples, offsetMS: offsetMS,
                                                        language: language, decode: decode)
        }
        guard offsetMS >= 0, samples.count <= Int32.max, offsetMS <= Int.max - samples.count / 16 else {
            throw SpeechFailure.recognitionFailed
        }
        var result: [RecognizedToken] = []
        var loss = RecognitionLoss()
        var reader = ImportReader(sections)
        var checked: [Int] = []
        var cursor = 0
        while cursor < samples.count {
            try Task.checkCancellation()
            let base = cursor
            let end = min(samples.count, base + analysisLimit)
            let batch = samples[base..<end]
            cursor = end
            // Use the same cheap silence check as the single native pass.
            guard audible(batch) else { continue }
            let plan = try HindiRecognition(batch, language: language)
            guard !plan.stationaryNoise else { continue }
            var windows = plan.windows
            if end < samples.count { cursor = base + windows.removeLast().lowerBound }

            func read(_ span: Range<Int>, _ mode: WhisperLanguage, checkGap: Bool = false) async throws -> [RecognizedToken] {
                let range = (base + span.lowerBound)..<(base + span.upperBound)
                let words = try await decode(samples[range], offsetMS + range.lowerBound / 16, mode, checkGap)
                try Task.checkCancellation()
                guard !repeated(words) else { throw Repetition() }
                return words
            }

            for window in windows {
                try Task.checkCancellation()
                var words: [RecognizedToken] = []
                var failed = false
                do {
                    words = try await read(window, language)
                } catch {
                    try checkRecoverable(error)
                    // Retry each affected sample once, with shorter spans for
                    // rapid Hindi or local language detection for mixed speech.
                    let prefix = (error as? PartialRecognitionFailure)?.tokens ?? []
                    let original = repeated(prefix) ? [] : prefix
                    for span in plan.split(window, invalidClock: error is InvalidClock) {
                        do {
                            let retry = try await read(span, plan.dense ? .hindi : .automatic)
                            guard !retry.isEmpty else { throw SpeechFailure.recognitionFailed }
                            words += retry
                        } catch {
                            try checkRecoverable(error)
                            failed = true
                            loss.record(offsetMS + (base + span.lowerBound) / 16,
                                        offsetMS + (base + span.upperBound) / 16)
                            let partial = (error as? PartialRecognitionFailure)?.tokens ?? []
                            if !partial.isEmpty, !repeated(partial) {
                                words += partial
                            } else {
                                // Keep complete evidence from the first pass only
                                // where the retry supplied no replacement.
                                let start = offsetMS + (base + span.lowerBound) / 16
                                let end = offsetMS + (base + span.upperBound) / 16
                                words += original.filter { ($0.startMS ?? -1) >= start && ($0.endMS ?? Int.max) <= end }
                            }
                        }
                    }
                    if words.isEmpty { words = original }
                }

                // Supplement only voiced holes. Never replace a successful word
                // or promote an untimed, low-confidence or looping guess.
                if language == .hinglish && !plan.dense && !failed {
                    checked.removeAll { $0 + minute <= base + window.lowerBound }
                    for gap in plan.gaps(words, offsetMS: offsetMS + base / 16) where checked.count < 2 {
                        checked.append(base + gap.samples.lowerBound)
                        do {
                            let extra = try await read(gap.samples, .hindi, checkGap: true)
                            let start = offsetMS + (base + gap.samples.lowerBound) / 16
                            let end = offsetMS + (base + gap.samples.upperBound) / 16
                            guard extra.count >= 3, extra.filter(hasHindi).count >= 2,
                                  extra.allSatisfy({ ($0.startMS ?? -1) >= start && ($0.endMS ?? Int.max) <= end })
                            else { continue }
                            words.insert(contentsOf: extra, at: gap.before)
                        } catch { try checkRecoverable(error) }
                    }
                }
                result += words
            }
            if cursor < samples.count {
                try await reader.deliver(result, through:offsetMS + cursor / 16, loss:loss)
            }
        }
        try Task.checkCancellation()
        return try loss.checked(result)
    }
}
