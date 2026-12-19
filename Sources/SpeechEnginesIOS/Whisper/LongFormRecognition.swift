import Foundation
import MeetingContract
import SpeechPipeline

/// Keep the original PCM timeline and one whole-meeting speaker pass.
/// A bounded Whisper call limits native scratch arrays (padded PCM, mel and
/// token energy). Retain Whisper's rolling context within each long call.
/// Feeding the last words into the next call amplified decoder errors on
/// repeated material. Never seed a section with an unverified transcript.
enum LongFormRecognition {
    static let rate = 16_000
    static let limit = 15 * 60 * rate
    // Keep the native rolling context intact on ordinary meetings. The Hindi
    // and mixed Hindi/English routes have their own silence-aware scheduler.
    static func isNeeded(sampleCount: Int, language: WhisperLanguage) -> Bool {
        !language.usesHindiDecoder && sampleCount > 2 * limit
    }

    static func nextEnd(_ samples: [Float], from cursor: Int, limit: Int) throws -> Int {
        try Task.checkCancellation()
        guard cursor >= 0, cursor <= samples.count, samples.count <= Int32.max,
              limit >= rate * 2, limit.isMultiple(of: 16), cursor.isMultiple(of: 16)
        else { throw SpeechFailure.recognitionFailed }
        let remaining = samples.count - cursor
        guard remaining > limit else { return samples.count }
        // Balance the calls. A short final fragment makes language detection
        // less reliable. Leave room for all remaining frames in later calls.
        let calls = 1 + (remaining - 1) / limit
        let target = remaining / calls
        let radius = min(12 * rate, limit / 20)
        let first = cursor + max(remaining - (calls - 1) * limit, target - radius)
        let last = cursor + min(limit, target + radius) / 16 * 16

        // Quietest 240 ms every 40 ms, preferring a later gap on ties.
        var best = Float.infinity, cut = last
        let frame = rate / 25
        for (index, center) in stride(from: last, through: first, by: -frame).enumerated() {
            if index.isMultiple(of: 32) { try Task.checkCancellation() }
            var power: Float = 0
            for value in samples[(center - 3 * frame)..<(center + 3 * frame)] {
                power += value * value
            }
            guard power.isFinite else { throw SpeechFailure.recognitionFailed }
            if power < best { cut = center; best = power }
        }
        return cut
    }

    static func finish(_ samples: [Float], offsetMS: Int, language: WhisperLanguage, limit: Int = limit,
                       decode: HindiRecognition.Decode) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        guard offsetMS >= 0, samples.count <= Int32.max, offsetMS <= Int.max - samples.count / 16,
              limit >= rate * 2, limit.isMultiple(of: 16) else { throw SpeechFailure.recognitionFailed }
        var result = [RecognizedToken](), cursor = 0
        var loss = RecognitionLoss()
        while cursor < samples.count {
            try Task.checkCancellation()
            let end = try nextEnd(samples, from: cursor, limit: limit)
            let startMS = offsetMS + cursor / 16
            let range = cursor..<end
            cursor = end
            guard HindiRecognition.audible(samples[range]) else { continue }
            do {
                let words = try await decode(samples[range], startMS, language, false)
                try Task.checkCancellation()
                result.append(contentsOf: words)
            } catch let failure as PartialRecognitionFailure {
                try Task.checkCancellation()
                result.append(contentsOf: failure.tokens)
                loss.record(startMS, offsetMS + end / 16)
            } catch SpeechFailure.recognitionFailed {
                try Task.checkCancellation()
                loss.record(startMS, offsetMS + end / 16)
            }
        }
        try Task.checkCancellation()
        let fixed: [RecognizedToken]
        do {
            fixed = try await RepetitionRecovery.recover(result, samples: samples, offsetMS: offsetMS,
                                                         language: language, decode: decode)
        } catch let failure as PartialRecognitionFailure {
            loss.include(failure)
            fixed = failure.tokens
        }
        return try loss.checked(fixed)
    }
}
