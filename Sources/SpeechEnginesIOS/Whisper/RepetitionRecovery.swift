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
        guard !failures.isEmpty else {
            return try await SparseSpeechRecovery.recover(original, samples: samples, offsetMS: offsetMS,
                                                           language: language, page: page, decode: decode)
        }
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
        var tinyBudget = max(1,samplesInPage.count / (300 * rate))
        for (index,run) in intervals.enumerated() {
            try Task.checkCancellation()
            let previous = next
            let nextFailure = index+1 < intervals.count ? intervals[index+1].lowerBound : original.count
            output.append(contentsOf:original[next..<run.lowerBound])
            next = run.upperBound
            let before = run.lowerBound == 0 ? pageStart : original[run.lowerBound-1].endMS
            let after = next == original.count ? pageEnd : original[next].startMS
            if let before, let after, language == .automatic || language == .english,
               run.lowerBound - previous >= 4, original.count - next >= 4, tinyBudget > 0,
               before >= pageStart, after <= pageEnd, after >= before, after - before < 600,
               original[run.lowerBound - 1].timing == .word, original[next].timing == .word {
                let left = before - min(8_000,before - pageStart)
                let right = after + min(8_000,pageEnd - after)
                let range = ((left-offsetMS)*16)..<((right-offsetMS)*16)
                if range.lowerBound >= lastSample, right-left >= 4_000,
                   HindiRecognition.audible(samples[range]) {
                    tinyBudget -= 1
                    let retry: [RecognizedToken]
                    do {
                        retry = try await decode(samples[range],left,language,true)
                    } catch {
                        try Task.checkCancellation()
                        guard error is PartialRecognitionFailure || error is HindiRecognition.Repetition ||
                              (error as? SpeechFailure) == .recognitionFailed else { throw error }
                        loss.unknown()
                        continue
                    }
                    try Task.checkCancellation()
                    if let cut = CollapsedLoopRecovery.boundary(original,run:run,retry:retry,window:left..<right),
                       cut.upperBound + 4 <= nextFailure {
                        // Both sides need a wording check, even when no
                        // replacement word remains between the anchors.
                        output[output.count-1].uncertainWording = true
                        var first = original[cut.upperBound]
                        first.uncertainWording = true
                        output.append(first)
                        next = cut.upperBound+1
                        lastSample = (after-offsetMS)*16
                        continue
                    }
                }
            }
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
        // A repaired loop and a separate stalled passage can occur in
        // one recording. Check remaining timings without starting inference.
        let finished = try loss.checked(output)
        return try await SparseSpeechRecovery.recover(finished, samples: samples, offsetMS: offsetMS,
                                                       language: language, page: page, reviewOnly: true,
                                                       decode: decode)
    }
}

/// Sometimes the decoder inserts a whole repeated sentence at the boundary
/// of two adjacent words. There is too little audio between those words for
/// the ordinary repair. Remove only a loop whose surrounding phrases are
/// heard back-to-back on a fresh, independent local read.
enum CollapsedLoopRecovery {
    static func boundary(_ source: [RecognizedToken], run: Range<Int>, retry: [RecognizedToken],
                         window: Range<Int>) -> Range<Int>? {
        let count = 4
        guard !run.isEmpty, run.lowerBound >= count, run.upperBound <= source.count - count,
              window.lowerBound >= 0, (4_000...16_600).contains(window.count),
              (8...128).contains(retry.count), !HindiRecognition.repeated(retry) else { return nil }
        let punctuation = CharacterSet(charactersIn: " .,?!।॥…“”\"")
        func key(_ token: RecognizedToken) -> String {
            token.text.lowercased().trimmingCharacters(in:punctuation)
        }
        func timed(_ words:ArraySlice<RecognizedToken>) -> Bool {
            var last = window.lowerBound
            for word in words {
                guard word.timing == .word, word.uncertainWording != true,
                      let start = word.startMS, let end = word.endMS, start >= last,
                      end > start, end <= window.upperBound, end - start <= 2_000 else { return false }
                last = end
            }
            return true
        }
        let heard = retry.map(key)
        func match(_ index:Int) -> Int? {
            let words = source[index..<(index + count)]
            guard timed(words) else { return nil }
            let keys = words.map(key)
            guard keys.allSatisfy({ !$0.isEmpty }), Set(keys).count >= 3 else { return nil }
            var hit: Int?
            for j in 0...(heard.count - count) where heard[j] == keys[0] {
                guard heard[j..<(j+count)].elementsEqual(keys) else { continue }
                guard hit == nil else { return nil }
                hit = j
            }
            guard let hit else { return nil }
            let found = retry[hit..<(hit + count)]
            guard timed(found), zip(words,found).allSatisfy({ a,b in
                guard let a0=a.startMS, let b0=b.startMS, let a1=a.endMS, let b1=b.endMS else { return false }
                return abs(a0-b0) <= 1_200 && abs(a1-b1) <= 1_200
            }) else { return nil }
            return hit
        }
        let l = run.lowerBound, r = run.upperBound
        guard let end = source[l-1].endMS, let start = source[r].startMS,
              window.contains(end), window.contains(start), start >= end, start-end < 600,
              let left = match(l-count) else { return nil }
        let right = left+count
        guard right + count <= retry.count, timed(retry[left..<(right+count)]) else { return nil }
        if match(r) == right { return run }
        // A word can appear on both sides of the broken segment. Keep it
        // once only if the second reading actually joins the two phrases.
        guard r + count < source.count, key(source[l-1]) == key(source[r]),
              timed(source[r..<(r+1+count)]), match(r+1) == right else { return nil }
        return l..<(r+1)
    }
}

/// Some final decodes stretch a few words over a whole passage without
/// hitting the repetition limit. Reread only that audio with a little
/// context. A skipped check or an inconclusive retry preserves the original.
enum SparseSpeechRecovery {
    private static let paddingMS = 5_400
    private static let anchorCount = 4

    static func recover(_ words: [RecognizedToken], samples: [Float], offsetMS: Int,
                        language: WhisperLanguage, page: Range<Int>?,
                        reviewOnly: Bool = false,
                        allowExtension: @Sendable () -> Bool = { allowExtendedRead() },
                        decode: HindiRecognition.Decode) async throws -> [RecognizedToken] {
        guard language == .automatic || language == .english, words.count >= 12,
              samples.count >= 12 * 16_000, offsetMS >= 0, offsetMS <= Int.max - samples.count / 16
        else { return words }
        let bounds = page ?? samples.indices
        guard bounds.lowerBound >= 0, bounds.upperBound <= samples.count,
              bounds.lowerBound.isMultiple(of: 16) else { return words }
        let pageStart = offsetMS + bounds.lowerBound / 16
        let pageEnd = offsetMS + bounds.upperBound / 16
        var budget = reviewOnly ? 0 : max(1, bounds.count / (300 * 16_000))
        var result = [RecognizedToken]()
        var kept = 0, cursor = 0, lastRead = pageStart

        func slow(_ token: RecognizedToken) -> Bool {
            guard token.timing == .word, let a = token.startMS, let b = token.endMS,
                  a >= pageStart, b <= pageEnd, b > a else { return false }
            return b - a >= 1_200
        }
        while cursor < words.count {
            if cursor.isMultiple(of: 128) { try Task.checkCancellation() }
            let i = cursor
            cursor += 1
            guard slow(words[i]), let start = words[i].startMS, var end = words[i].endMS else { continue }
            while cursor < words.count, slow(words[cursor]), let t = words[cursor].startMS,
                  t >= end, t - end <= 1_600, let next = words[cursor].endMS {
                end = next
                cursor += 1
            }
            // A decoder can also stretch a handful of words over a whole
            // window, with one untimed filler in the middle. Do not consume
            // either side if it is already eligible for the ordinary check.
            let ordinary = cursor - i >= 4 && (12_000...30_000).contains(end - start)
            if !ordinary {
                let firstCount = cursor - i
                if (2...3).contains(firstCount), cursor + 2 < words.count,
                   words[cursor].timing == .unknown, words[cursor].startMS == nil,
                   words[cursor].endMS == nil, let previous = words[cursor-1].startMS,
                   end - previous >= 2_500, slow(words[cursor+1]),
                   let nextStart = words[cursor+1].startMS, let nextEnd = words[cursor+1].endMS,
                   nextStart >= end, nextStart - end <= 1_600, nextEnd - nextStart >= 2_500 {
                    var limit = cursor + 2, tail = nextEnd
                    while limit < words.count, limit - cursor <= 4, slow(words[limit]),
                          let a = words[limit].startMS, let b = words[limit].endMS,
                          a >= tail, a - tail <= 1_600 {
                        tail = b
                        limit += 1
                    }
                    guard (2...3).contains(limit - cursor - 1), (18_000...45_000).contains(tail - start)
                    else { continue }
                    end = tail
                    cursor = limit
                } else {
                    guard (4...9).contains(firstCount), (30_001...45_000).contains(end - start)
                    else { continue }
                }
            }
            // A short-window check can fail on exactly the same speech as
            // an extended one. A sustained stall is worth marking even
            // after the section's decode budget has already been spent.
            let duration = end - start
            let warnIfUnresolved = !ordinary || (
                duration >= 18_000 && cursor - i <= duration / 2_500 &&
                words[i..<cursor].contains { token in
                    guard let a = token.startMS, let b = token.endMS else { return false }
                    return b - a >= 6_000
                }
            )
            guard i >= kept else { continue }
            let context = ordinary ? paddingMS : min(10_000, (59_000 - (end-start)) / 2)
            let left = start - min(context, start - pageStart)
            let right = end + min(context, pageEnd - end)
            let canRetry = budget > 0 && left >= lastRead &&
                i - kept >= anchorCount && words.count - cursor >= anchorCount
            guard canRetry || warnIfUnresolved else { continue }
            try Task.checkCancellation()
            guard speechEnergy(samples, in: ((start - offsetMS) * 16)..<((end - offsetMS) * 16))
            else { continue }
            var candidate: (range: Range<Int>, words: [RecognizedToken])?
            if canRetry && (ordinary || allowExtension()) {
                budget -= 1
                lastRead = right
                let audio = samples[((left - offsetMS) * 16)..<((right - offsetMS) * 16)]
                do {
                    // checkGap also checks per-segment no-speech and token confidence.
                    let retry = try await decode(audio, left, language, true)
                    try Task.checkCancellation()
                    candidate = replacement(in:words, run:i..<cursor, retry:retry, window:left..<right)
                } catch {
                    try Task.checkCancellation()
                    guard error is PartialRecognitionFailure || error is HindiRecognition.Repetition ||
                          (error as? SpeechFailure) == .recognitionFailed else { throw error }
                }
            }
            if let fix = candidate, fix.range.lowerBound >= kept {
                result.append(contentsOf: words[kept..<fix.range.lowerBound])
                result.append(contentsOf: fix.words)
                kept = fix.range.upperBound
            } else if warnIfUnresolved {
                // Preserve every original word, ID position and time. A
                // failed check must not turn a very sparse span into a task.
                result.append(contentsOf: words[kept..<i])
                for var word in words[i..<cursor] {
                    word.uncertainWording = true
                    result.append(word)
                }
                kept = cursor
            }
        }
        try Task.checkCancellation()
        guard kept > 0 else { return words }
        result.append(contentsOf: words[kept...])
        return result
    }

    /// Keep this additional pass out of Low Power Mode and hot sessions.
    private static func allowExtendedRead() -> Bool {
        #if os(iOS)
        let device = ProcessInfo.processInfo
        return !device.isLowPowerModeEnabled &&
            device.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
        #else
        return true
        #endif
    }

    // Screen out long pauses and steady noise before paying for inference.
    private static func speechEnergy(_ samples: [Float], in range: Range<Int>) -> Bool {
        let frame = 3_200
        var power = [Float]()
        for start in stride(from: range.lowerBound, through: range.upperBound - frame, by: frame) {
            var energy: Float = 0
            for value in samples[start..<(start + frame)] { energy += value * value }
            guard energy.isFinite else { return false }
            power.append(energy)
        }
        power.sort()
        return power[power.count / 2] > Float(frame) * 0.000016 &&
               power[power.count * 9 / 10] > power[power.count / 10] * 4
    }

    /// Find a unique four-word match just outside each suspect boundary.
    /// Either edge can include one short additional word if the retry
    /// tokenized a contraction differently. The anchors themselves never move.
    static func replacement(in original: [RecognizedToken], run: Range<Int>, retry: [RecognizedToken],
                            window: Range<Int>) -> (range: Range<Int>, words: [RecognizedToken])? {
        guard run.lowerBound >= anchorCount, run.upperBound <= original.count - anchorCount,
              !run.isEmpty, window.lowerBound >= 0, (12_000...59_000).contains(window.count),
              (24...260).contains(retry.count), !HindiRecognition.repeated(retry) else { return nil }
        let trim = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
        func key(_ token: RecognizedToken) -> String { token.text.lowercased().trimmingCharacters(in: trim) }
        let keys = retry.map(key)
        func edge(_ left: Bool) -> (original: Int, retry: Int, time: Int)? {
            for step in 0...1 {
                let at = left ? run.lowerBound - step : run.upperBound + step
                let index = left ? at - anchorCount : at
                guard index >= 0, index + anchorCount <= original.count else { continue }
                if step > 0 {
                    let extra = original[left ? at : at - 1]
                    guard extra.timing == .word, let a = extra.startMS, let b = extra.endMS,
                          a >= window.lowerBound, b <= window.upperBound, b > a, b - a < 800 else { continue }
                }
                let anchor = original[index..<(index + anchorCount)]
                guard anchor.allSatisfy({ $0.uncertainWording != true }),
                      let clock = left ? anchor.last?.endMS : anchor.first?.startMS, window.contains(clock)
                else { continue }
                let phrase = anchor.map(key)
                guard phrase.allSatisfy({ !$0.isEmpty }), Set(phrase).count >= 3,
                      phrase.joined().count >= 9 else { continue }
                var match: Int?
                for k in 0...(keys.count - anchorCount) where keys[k] == phrase[0] {
                    guard keys[k..<(k + anchorCount)].elementsEqual(phrase) else { continue }
                    guard match == nil else { return nil }
                    match = left ? k + anchorCount : k
                }
                guard let match, let time = left ? retry[match - 1].endMS : retry[match].startMS,
                      window.contains(time), abs(clock - time) <= 1_200 else { continue }
                return (at, match, clock)
            }
            return nil
        }
        guard let before = edge(true), let after = edge(false), before.retry < after.retry,
              after.time > before.time,
              retry[(before.retry - anchorCount)..<(after.retry + anchorCount)].allSatisfy({
                  $0.uncertainWording != true
              }) else { return nil }
        let duration = after.time - before.time
        var restored = Array(retry[before.retry..<after.retry])
        let replaced = before.original..<after.original
        guard duration >= 12_000, restored.count >= replaced.count + 12,
              restored.count * 1_000 >= duration, restored.count * 1_000 <= duration * 6,
              Set(keys[before.retry..<after.retry]).count >= 10 else { return nil }
        var timed = 0
        for k in restored.indices {
            guard let a = restored[k].startMS, let b = restored[k].endMS,
                  a >= window.lowerBound, b <= window.upperBound, b > a,
                  b > before.time, a < after.time else { return nil }
            if restored[k].timing == .word {
                guard b - a <= 5_000, before.time - a <= 500, b - after.time <= 500 else { return nil }
                timed += 1
            } else {
                // A coarse timestamp covers the segment's whole sentence.
                // Keep that quality and only the intersection with the verified
                // interval. Individual words must still be timed independently.
                guard restored[k].timing == .segment, b - a <= 8_000,
                      min(after.time,b) - max(before.time,a) >= 1_000 else { return nil }
            }
            restored[k].startMS = max(before.time, a)
            restored[k].endMS = min(after.time, b)
            // A second, different hearing can fix omissions. It cannot
            // establish a name, an owner or a deadline without review.
            restored[k].uncertainWording = true
        }
        guard timed * 5 >= restored.count * 4 else { return nil }
        return (replaced, restored)
    }
}
