import Foundation
import MeetingContract
import SpeechPipeline
import SpeechText

/// Append verified sections to a transient, unlabelled reader during file
/// import. Never cross a missing interval, stream a raw decoder loop or
/// retain the PCM. The complete reading supersedes these passages.
struct ImportReader {
    let send: SessionInference.Section?
    private var consumed = 0
    private var throughMS = 0

    init(_ send: SessionInference.Section?) { self.send = send }

    mutating func deliver(_ result: [RecognizedToken], through endMS: Int, loss: RecognitionLoss) async throws {
        guard let send, !loss.hasFailure, consumed < result.count, endMS > throughMS else { return }
        try Task.checkCancellation()
        let section = Array(result[consumed...])
        let duration = endMS - throughMS
        consumed = result.count
        throughMS = endMS
        guard !RepetitionRecovery.musicMarkersOnly(section,durationMS:duration),
              !section.contains(where: { $0.uncertainWording == true }) else { return }
        let text = FinalTextBuilder.build(final:section, drafts:[], captureDurationMS:endMS)
        guard text.words.contains(where: { word in word.text.contains { $0.isLetter || $0.isNumber } }) else { return }
        let paragraphs = SessionInference.paragraphs(words: text.words)
        try Task.checkCancellation()
        if !paragraphs.isEmpty { await send(endMS,paragraphs) }
        try Task.checkCancellation()
    }
}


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

        return try quietPoint(samples[...], first: first, last: last)
    }

    /// Quietest 240 ms every 40 ms, preferring a later gap on ties.
    private static func quietPoint(_ samples: ArraySlice<Float>, first: Int, last: Int) throws -> Int {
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

    struct LanguageEvidence: Sendable {
        let id: Int32
        let confidence: Float
    }
    typealias Probe = @Sendable (ArraySlice<Float>) async throws -> LanguageEvidence?

    /// Whisper infers one language from the opening of each call. A greeting
    /// in a different language can bias the entire meeting. Only reconsider
    /// ambiguous openings if two later, disjoint windows agree. Both sides
    /// still use automatic transcription in the language actually spoken.
    static func openingSplit(_ samples: ArraySlice<Float>, language: WhisperLanguage,
                             probe: Probe?) async throws -> Int? {
        try Task.checkCancellation()
        guard language == .automatic, samples.count >= 300 * rate, let probe else { return nil }
        let start = samples.startIndex
        func check(_ index: Int) async throws -> LanguageEvidence? {
            try Task.checkCancellation()
            let clip = samples[index..<(index + 30 * rate)]
            guard HindiRecognition.audible(clip) else { return nil }
            let reading = try await probe(clip)
            try Task.checkCancellation()
            guard let reading, reading.id >= 0, (0...1).contains(reading.confidence) else { return nil }
            return reading
        }
        guard let first = try await check(start), first.confidence < 0.80 else { return nil }
        // A near tie can choose the right language yet carry words from
        // the introduction forward. A clearer opening needs an actual switch.
        guard let second = try await check(start + 60 * rate), second.confidence >= 0.90,
              second.id != first.id || first.confidence < 0.55,
              let third = try await check(start + 90 * rate), third.id == second.id,
              third.confidence >= 0.90 else { return nil }
        return try quietPoint(samples, first: start + 40 * rate, last: start + 50 * rate)
    }

    static func finish(_ samples: [Float], offsetMS: Int, language: WhisperLanguage, limit: Int = limit,
                       probe: Probe? = nil, firstSplit: Int? = nil,
                       sections: SessionInference.Section? = nil, requireComplete: Bool = false,
                       decode: HindiRecognition.Decode) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        guard offsetMS >= 0, samples.count <= Int32.max, offsetMS <= Int.max - samples.count / 16,
              limit >= rate * 2, limit.isMultiple(of: 16) else { throw SpeechFailure.recognitionFailed }
        if let firstSplit {
            guard firstSplit > 0, firstSplit < samples.count, firstSplit.isMultiple(of: 16),
                  samples.count <= limit else { throw SpeechFailure.recognitionFailed }
        }
        var result = [RecognizedToken](), cursor = 0
        var remainder: Int?
        var loss = RecognitionLoss()
        var reader = ImportReader(sections)
        while cursor < samples.count {
            try Task.checkCancellation()
            let end: Int
            if let tail = remainder {
                end = tail
                remainder = nil
            } else {
                let pageEnd = try nextEnd(samples, from: cursor, limit: limit)
                let split: Int?
                if cursor == 0, let firstSplit { split = firstSplit }
                else { split = try await openingSplit(samples[cursor..<pageEnd], language: language, probe: probe) }
                if let split {
                    remainder = pageEnd
                    end = split
                } else {
                    end = pageEnd
                }
            }
            let startMS = offsetMS + cursor / 16
            let range = cursor..<end
            cursor = end
            guard HindiRecognition.audible(samples[range]) else { continue }
            let endMS = offsetMS + end / 16
            let words: [RecognizedToken]
            do {
                words = try await decode(samples[range], startMS, language, false)
            } catch let failure as PartialRecognitionFailure {
                if requireComplete { throw failure }
                words = failure.tokens
                loss.record(startMS, endMS)
            } catch SpeechFailure.recognitionFailed {
                if requireComplete { throw SpeechFailure.recognitionFailed }
                loss.record(startMS, endMS)
                continue
            }
            // The decoder operated on exactly this interval. Even if its
            // timestamps collapse, the damage cannot extend to another
            // page. Keep the original sample clock for a single speaker pass.
            do {
                let fixed = try await RepetitionRecovery.recover(words, samples: samples, offsetMS: offsetMS,
                                                                  language: language, page: range, decode: decode)
                result.append(contentsOf: fixed)
                if end < samples.count {
                    try await reader.deliver(result,through:endMS,loss:loss)
                }
            } catch let failure as PartialRecognitionFailure {
                if requireComplete { throw failure }
                result.append(contentsOf: failure.tokens)
                if failure.missingMS.isEmpty ||
                    failure.missingMS.contains(where: { $0.lowerBound < startMS || $0.upperBound > endMS }) {
                    loss.record(startMS, endMS)
                } else {
                    loss.include(failure)
                }
            } catch SpeechFailure.recognitionFailed {
                if requireComplete { throw SpeechFailure.recognitionFailed }
                loss.record(startMS, endMS)
            }
        }
        return try loss.checked(result)
    }
}

/// A single whole-call failure with no trustworthy time bounds would
/// invalidate every speaker assignment. In that rare case read the audio
/// once more in independent sections. Never narrow an unknown gap by
/// guessing, stitch in a partial read, or reuse its words as a prompt.
enum UnlocatedSpeechRecovery {
    private static let rate = LongFormRecognition.rate
    private static let minimumWords = 24

    static func recover(_ failure: PartialRecognitionFailure, samples: [Float], offsetMS: Int,
                        language: WhisperLanguage,
                        decode: HindiRecognition.Decode) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        guard failure.missingMS.isEmpty, failure.tokens.count >= minimumWords,
              (60 * rate ... 2 * LongFormRecognition.limit).contains(samples.count),
              language == .automatic || language == .english,
              offsetMS >= 0, offsetMS <= Int.max - samples.count / 16 else { throw failure }
        let endMS = offsetMS + samples.count / 16
        guard failure.tokens.lazy.filter({ valid($0, within:offsetMS..<endMS) })
            .prefix(minimumWords).count == minimumWords else { throw failure }
        // Balance two or three independently decoded sections. A loop can
        // still use its normal short repair, but this recheck cannot recurse.
        let cap = min(600 * rate, (samples.count / 32 + 1) * 16 + 2 * rate)
        let alternate: [RecognizedToken]
        do {
            alternate = try await LongFormRecognition.finish(samples, offsetMS:offsetMS, language:language,
                                                               limit:cap, requireComplete:true, decode:decode)
        } catch {
            try Task.checkCancellation()
            if error is PartialRecognitionFailure || error is HindiRecognition.Repetition ||
                (error as? SpeechFailure) == .recognitionFailed { throw failure }
            throw error
        }
        try Task.checkCancellation()
        guard alternate.allSatisfy({ valid($0,within:offsetMS..<endMS) ||
                                      ($0.startMS == nil && $0.endMS == nil) }),
              !RepetitionRecovery.musicMarkersOnly(alternate, durationMS:endMS-offsetMS),
              RepetitionRecovery.invalidRuns(in:alternate).isEmpty,
              let result = try checked(failure.tokens, alternate, within:offsetMS..<endMS)
        else { throw failure }
        return result
    }

    private static func valid(_ word: RecognizedToken, within range: Range<Int>) -> Bool {
        guard word.timing != .unknown, let a = word.startMS, let b = word.endMS else { return false }
        return a >= range.lowerBound && b > a && b <= range.upperBound
    }

    private struct Phrase: Hashable { let left, middle, right: String }
    /// Require exact neighboring words and a compatible time on both reads.
    /// One phrase can corroborate one occurrence only. A dropped negation
    /// also changes the surrounding phrases. Flag those words for review.
    static func checked(_ original: [RecognizedToken], _ other: [RecognizedToken],
                        within span: Range<Int>) throws -> [RecognizedToken]? {
        try Task.checkCancellation()
        guard span.lowerBound >= 0, !span.isEmpty, original.count >= minimumWords,
              other.count >= minimumWords else { return nil }
        let trim = CharacterSet(charactersIn: " .,?!।॥…“”\"")
        func keys(_ list:[RecognizedToken]) -> [String] {
            list.map { $0.text.lowercased().trimmingCharacters(in:trim) }
        }
        func phrase(_ list:[String], _ i:Int) -> Phrase {
            Phrase(left:i > 0 ? list[i-1] : "",middle:list[i],right:i+1 < list.count ? list[i+1] : "")
        }
        var times = [Phrase:[Int]]()
        var originalBins = [Int:Int](), supportedBins = Set<Int>()
        let before = keys(original)
        for (i,word) in original.enumerated() {
            if i.isMultiple(of:256) { try Task.checkCancellation() }
            guard word.uncertainWording != true, valid(word,within:span), let t = word.startMS,
                  !before[i].isEmpty else { continue }
            times[phrase(before,i),default:[]].append(t)
            originalBins[(t-span.lowerBound)/30_000, default:0] += 1
        }
        var matched = 0, result = other, consumed = [Phrase:Int]()
        let after = keys(other)
        for (i,word) in other.enumerated() {
            if i.isMultiple(of:256) { try Task.checkCancellation() }
            let key = phrase(after,i)
            if word.uncertainWording != true, valid(word,within:span),
               let time = word.startMS, let list = times[key] {
                var cursor = consumed[key,default:0]
                while cursor < list.count && time - list[cursor] > 3_000 { cursor += 1 }
                consumed[key] = cursor
                if cursor < list.count && abs(time - list[cursor]) <= 3_000 {
                    consumed[key] = cursor + 1
                    supportedBins.insert((list[cursor]-span.lowerBound)/30_000)
                    matched += 1
                    continue
                }
            }
            result[i].uncertainWording = true
        }
        try Task.checkCancellation()
        // Reject a fluent alternate if it drops a substantial passage
        // completely, even when the rest of the transcript agrees.
        guard matched * 10 >= 7 * max(original.count,other.count),
              originalBins.allSatisfy({ $0.value < 10 || supportedBins.contains($0.key) })
        else { return nil }
        return result
    }
}
