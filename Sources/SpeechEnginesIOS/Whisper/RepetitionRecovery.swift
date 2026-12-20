import Foundation
import MeetingContract
import SpeechPipeline

/// Collect known failed spans from the original clock. Unknown boundaries
/// must never make the rest of a damaged pass look reliable.
struct RecognitionLoss {
    private var ranges = [Range<Int>]()
    private var unbounded = false

    var hasFailure: Bool { unbounded || !ranges.isEmpty }
    mutating func unknown() { unbounded = true }

    mutating func record(_ startMS: Int, _ endMS: Int) {
        guard startMS >= 0, endMS > startMS else { unbounded = true; return }
        ranges.append(startMS..<endMS)
    }

    mutating func include(_ failure: PartialRecognitionFailure) {
        guard !failure.missingMS.isEmpty else { unbounded = true; return }
        for range in failure.missingMS { record(range.lowerBound, range.upperBound) }
    }

    func checked(_ tokens: [RecognizedToken]) throws -> [RecognizedToken] {
        try Task.checkCancellation()
        guard unbounded || !ranges.isEmpty else { return tokens }
        guard !tokens.isEmpty else { throw SpeechFailure.recognitionFailed }
        guard !unbounded else { throw PartialRecognitionFailure(tokens: tokens) }
        var ordered = [Range<Int>]()
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = ordered.last, last.upperBound >= range.lowerBound {
                ordered[ordered.count - 1] = last.lowerBound..<max(last.upperBound, range.upperBound)
            } else {
                ordered.append(range)
            }
        }
        throw PartialRecognitionFailure(tokens: tokens, missingMS: ordered)
    }
}

/// Long, low-confidence decoder loops can bury minutes of real speech. Keep
/// the ordinary full-context result byte-for-byte. Only retry the time between
/// stable words around a degenerate run, once, against the original PCM.
enum RepetitionRecovery {
    private static let rate = 16_000
    private static let minimumWords = 12

    /// Some instrumental tracks yield enormous single-token spans, musical
    /// symbols, and a handful of fillers. Only reject the entire result when
    /// it contains no other words at all. Keep genuine speech over music.
    static func musicMarkersOnly(_ tokens: [RecognizedToken], durationMS: Int) -> Bool {
        guard durationMS >= 30_000, tokens.count >= 3, tokens.count <= durationMS / 2_000 else { return false }
        let filler: Set<String> = ["uh","um","hmm","so","oh","ah","do","thank","you","thanks"]
        let articles: Set<Substring> = ["a", "an", "the"]
        var markers = 0, long = 0
        for token in tokens {
            let words = token.text.lowercased().split { !$0.isLetter && !$0.isNumber }
            let span: Int
            if let a = token.startMS, let b = token.endMS, a >= 0, b > a { span = b - a }
            else { span = 0 }
            if token.text.contains(where: { "¶♫♪♬".contains($0) }) { markers += 1 }
            for word in words {
                if word == "music" || word == "instrumental" { markers += 1 }
                // A lone article stretched over seconds is a common artifact
                // between music symbols. Preserve normal spoken timing.
                else if words.count == 1 && articles.contains(word) && span >= 3_000 { continue }
                else if !filler.contains(String(word)) { return false }
            }
            if span >= 5_000 { long += 1 }
        }
        return markers >= 2 && long * 2 >= tokens.count
    }

    static func invalidRuns(in tokens: [RecognizedToken]) -> [Range<Int>] {
        guard tokens.count >= minimumWords else { return [] }
        let trim = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        let keys = tokens.map { $0.text.lowercased().trimmingCharacters(in: trim) }
        var runs = [Range<Int>]()
        var start = 0
        while start <= keys.count - minimumWords {
            var found = start
            for period in 1...min(16, (keys.count - start) / 4) {
                let length = max(minimumWords, 4 * period)
                guard keys[start] == keys[start + period] else { continue }
                var cursor = start + period
                while cursor < keys.count && keys[cursor] == keys[cursor - period] { cursor += 1 }
                guard cursor - start >= length else { continue }
                let range = start..<cursor
                // Keep a real repeated answer or a measured drill. Missing
                // timestamps and impossible density distinguish decoder loops.
                var missing = 0, last = -1
                for word in tokens[range] {
                    if let a = word.startMS, let b = word.endMS, a >= last, b > a {
                        last = b
                    } else { missing += 1 }
                }
                let dense: Bool
                if let a = tokens[start].startMS, let b = tokens[cursor-1].endMS, a >= 0, b > a {
                    dense = b - a < 85 * range.count
                } else { dense = false }
                // A forced repeated phrase often shares the last word's
                // timing with the first, once per decoder segment.
                let repeatedSentence = period >= 3 && range.count >= 16 && missing * 6 >= range.count
                // Hallucinated words can have perfectly monotonic generated
                // timestamps. Test for repeated patterns locked to the decoder's
                // whole-second grid *and* corroborating bad timings.
                var gridPairs = 0, validPairs = 0, elongated = false
                for k in range {
                    guard let t = tokens[k].startMS, t >= 0 else { continue }
                    if let end = tokens[k].endMS, end > t, end - t > 4_000 { elongated = true }
                    if k < start + period { continue }
                    guard let other = tokens[k-period].startMS, other >= 0, t > other else { continue }
                    validPairs += 1
                    if t - other <= 10_000 && (t - other).isMultiple(of: 1_000) { gridPairs += 1 }
                }
                let clockLocked = gridPairs >= 8 && gridPairs * 10 >= validPairs * 8 &&
                    (missing > 0 || elongated || period > 1)
                // A decoder can invent a long, accelerating sentence with
                // plausible individual times. Ten consecutive identical
                // phrases or a common clock across 40+ words merits a check.
                let stuckPhrase = period >= 2 && range.count >= 40 &&
                    (gridPairs >= 8 || missing > 1 || range.count >= period * 10)
                if missing * 4 >= range.count || repeatedSentence || dense || clockLocked || stuckPhrase {
                    runs.append(range)
                    found = cursor
                    break
                }
                // A long measured sequence should also be a linear-time scan.
                found = max(found, cursor - period + 1)
                break
            }
            start = max(start + 1, found)
        }
        return runs
    }

    /// Split only failed regions. A long paged recording benefits from quiet
    /// cuts. For ordinary meetings prefer a full 24 seconds of context so
    /// a weak opening does not get isolated from the first spoken sentence.
    static func slices(_ samples: [Float], interval: Range<Int>, atPauses: Bool = true) -> [Range<Int>] {
        var cursor = interval.lowerBound
        var result = [Range<Int>]()
        while interval.upperBound - cursor > 24 * rate {
            let upper = min(cursor + 24 * rate, interval.upperBound - 4 * rate) / 16 * 16
            var cut = upper
            if atPauses {
                var quietest = Float.greatestFiniteMagnitude
                for center in stride(from: upper, through: cursor + 16 * rate, by: -rate / 10) {
                    var score: Float = 0
                    for value in samples[(center - 1280)..<(center + 1280)] { score += value * value }
                    if score < quietest { cut = center; quietest = score }
                }
            }
            result.append(cursor..<cut)
            cursor = cut
        }
        if cursor < interval.upperBound { result.append(cursor..<interval.upperBound) }
        return result
    }

    static func recover(_ original: [RecognizedToken], samples: [Float], offsetMS: Int,
                        language: WhisperLanguage, page: Range<Int>? = nil,
                        decode: HindiRecognition.Decode) async throws -> [RecognizedToken] {
        try Task.checkCancellation()
        let failures = invalidRuns(in: original)
        guard !failures.isEmpty else { return original }
        let durationMS = samples.count / 16
        guard offsetMS >= 0, offsetMS <= Int.max - durationMS else { throw SpeechFailure.recognitionFailed }
        let samplesInPage = page ?? samples.indices
        guard samplesInPage.lowerBound >= 0, samplesInPage.upperBound <= samples.count,
              samplesInPage.lowerBound.isMultiple(of: 16), !samplesInPage.isEmpty,
              samplesInPage.upperBound == samples.count || samplesInPage.upperBound.isMultiple(of: 16)
        else { throw SpeechFailure.recognitionFailed }
        let pageStart = offsetMS + samplesInPage.lowerBound / 16
        let pageEnd = offsetMS + samplesInPage.upperBound / 16
        var intervals: [Range<Int>] = []
        for run in failures {
            var i = run.lowerBound, j = run.upperBound
            while i > 0 && original[i-1].endMS == nil { i -= 1 }
            while j < original.count && original[j].startMS == nil { j += 1 }
            // A segment timestamp covers *all* words in a decoder segment.
            // A loop in the same segment can otherwise appear to last zero
            // milliseconds. Re-read the shared audio back to word-level
            // boundaries. Never borrow a word from another page.
            let left = i == 0 ? pageStart : original[i-1].endMS
            let right = j == original.count ? pageEnd : original[j].startMS
            if let left, let right, left >= pageStart, right >= pageStart,
               left <= pageEnd, right <= pageEnd, right - left < 600 {
                while i > 0 && (original[i-1].timing != .word || original[i-1].endMS == nil) { i -= 1 }
                while j < original.count && (original[j].timing != .word || original[j].startMS == nil) { j += 1 }
            }
            if let last = intervals.last {
                // Two loops can straddle one garbled, partially timed clause.
                // Decode that entire utterance together, never stitch a new
                // half-sentence to a doubtful one across an arbitrary cut.
                let bridge = original[last.upperBound..<max(i,last.upperBound)]
                let short = bridge.count <= 12 && bridge.contains { $0.timing != .word } &&
                    (bridge.last?.endMS).flatMap { end in bridge.first?.startMS.map { start in
                        start >= 0 && end >= start && end - start <= 2_000
                    }} == true
                if i <= last.upperBound || short {
                    intervals[intervals.count - 1] = last.lowerBound..<max(j,last.upperBound)
                    continue
                }
            }
            intervals.append(i..<j)
        }
        var output: [RecognizedToken] = []
        // A four-minute cap used to erase an entire longer failure.
        // Each damaged sample can be heard once more, even in a long
        // meeting. The remainder, including any good tail, stays untouched.
        var next = 0, lastSample = samplesInPage.lowerBound, loss = RecognitionLoss()
        let paged = LongFormRecognition.isNeeded(sampleCount: samples.count, language: language)
        for run in intervals {
            try Task.checkCancellation()
            output.append(contentsOf:original[next..<run.lowerBound])
            next = run.upperBound
            let before = run.lowerBound == 0 ? pageStart : original[run.lowerBound-1].endMS
            let after = next == original.count ? pageEnd : original[next].startMS
            guard let before, let after, before >= pageStart, after <= pageEnd, after > before,
                  after - before >= 600 else { loss.unknown(); continue }
            let low = (before - offsetMS) * 16
            let high = next == original.count ? samplesInPage.upperBound : (after - offsetMS) * 16
            guard low >= lastSample else { loss.unknown(); continue }
            lastSample = high
            for part in slices(samples, interval: low..<high, atPauses: paged) {
                try Task.checkCancellation()
                if !HindiRecognition.audible(samples[part]) { continue }
                let at = offsetMS + part.lowerBound / 16
                let end = offsetMS + part.upperBound / 16
                do {
                    let retry = try await decode(samples[part], at, language, false)
                    try Task.checkCancellation()
                    guard !retry.isEmpty, !HindiRecognition.repeated(retry),
                          retry.allSatisfy({ word in
                              (word.startMS ?? at) >= at && (word.endMS ?? end) <= end
                          }), retry.contains(where: { $0.startMS != nil && $0.endMS != nil })
                    else { loss.record(at, end); continue }
                    output.append(contentsOf:retry)
                } catch {
                    try Task.checkCancellation()
                    guard error is PartialRecognitionFailure || error is HindiRecognition.Repetition ||
                            (error as? SpeechFailure) == .recognitionFailed else { throw error }
                    loss.record(at, end)
                }
            }
        }
        output.append(contentsOf:original[next...])
        try Task.checkCancellation()
        return try loss.checked(output)
    }
}
