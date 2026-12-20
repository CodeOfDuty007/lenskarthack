import Foundation
import MeetingContract

/// Converts one whisper.cpp segment at a time. All decoder times are in
/// 10 ms ticks relative to the beginning of the supplied audio, not the segment.
public enum WhisperTokenMerger {
    public typealias Piece = (text: String, t0: Int64, t1: Int64, isSpecial: Bool)
    public typealias BytePiece = (bytes: [UInt8], t0: Int64, t1: Int64, isSpecial: Bool)

    /// For tokens already decoded as complete Unicode strings. Use -1 for
    /// unavailable timestamps. The original whitespace belongs to the words.
    public static func merge(_ tokens: [Piece], segmentT0: Int64, segmentT1: Int64,
                             offsetMS: Int, durationMS: Int? = nil) throws -> [RecognizedToken] {
        try mergeBytes(tokens.map { (Array($0.text.utf8), $0.t0, $0.t1, $0.isSpecial) },
                       segmentT0: segmentT0, segmentT1: segmentT1, offsetMS: offsetMS, durationMS: durationMS)
    }

    /// Native BPE tokens can divide a UTF-8 scalar. Decode only after joining
    /// the ordinary bytes. Reject a malformed segment instead of silently
    /// inserting replacement characters. Never render control tokens.
    public static func mergeBytes(_ tokens: [BytePiece], segmentT0: Int64, segmentT1: Int64,
                                  offsetMS: Int, durationMS: Int? = nil) throws -> [RecognizedToken] {
        var bytes: [UInt8] = []
        var owners: [Int] = []
        for (index, token) in tokens.enumerated() where !token.isSpecial {
            bytes.append(contentsOf: token.bytes)
            owners.append(contentsOf: repeatElement(index, count: token.bytes.count))
        }
        guard let text = String(bytes: bytes, encoding: .utf8) else { throw SpeechFailure.recognitionFailed }
        let runs = text.split(whereSeparator: \.isWhitespace)
        guard !runs.isEmpty else { return [] }

        func span(_ t0: Int64, _ t1: Int64) -> Range<Int>? {
            guard offsetMS >= 0, t0 >= 0, t1 > t0, t1 <= Int.max / 10 else { return nil }
            let start = Int(t0) * 10
            let end = min(Int(t1) * 10, durationMS ?? Int.max)
            guard start < end, end <= Int.max - offsetMS else { return nil }
            return (offsetMS + start)..<(offsetMS + end)
        }

        let segment = span(segmentT0, segmentT1)
        var result: [RecognizedToken] = []
        var previousEnd = text.startIndex
        var previousOwner: Int?
        for run in runs {
            let original = String(text[previousEnd..<run.endIndex])
            previousEnd = run.endIndex
            // Standalone closing punctuation belongs to the preceding word.
            // Its whitespace and script survive, but it adds no speech time.
            if !result.isEmpty && run.allSatisfy(isClosingPunctuation) {
                result[result.count - 1].text += original
                continue
            }

            let first = owners[text.utf8.distance(from: text.startIndex, to: run.startIndex)]
            let last = owners[text.utf8.distance(from: text.startIndex, to: run.endIndex) - 1]
            // A single piece spanning two words supplies no individual times.
            let shared = previousOwner == first
            if shared {
                result[result.count - 1] = word(result[result.count - 1].text, nil, segment)
            }
            previousOwner = last
            var timing: Range<Int>?
            var previousStart = 0
            for index in first...last {
                let token = tokens[index]
                guard !token.isSpecial, !token.bytes.isEmpty else { continue }
                if let piece = String(bytes: token.bytes, encoding: .utf8),
                   piece.allSatisfy({ $0.isWhitespace || isClosingPunctuation($0) }) { continue }
                guard !shared, let next = span(token.t0, token.t1),
                      next.lowerBound >= previousStart,
                      next.upperBound >= (timing?.upperBound ?? 0) else {
                    timing = nil
                    break
                }
                previousStart = next.lowerBound
                timing = (timing?.lowerBound ?? next.lowerBound)..<next.upperBound
            }
            result.append(word(original, timing, segment))
        }
        result[result.count - 1].text += text[previousEnd...]
        return result
    }

    private static func word(_ text: String, _ timing: Range<Int>?, _ segment: Range<Int>?) -> RecognizedToken {
        let bounds = timing ?? segment
        return RecognizedToken(text: text, startMS: bounds?.lowerBound, endMS: bounds?.upperBound,
                               timing: timing != nil ? .word : segment != nil ? .segment : .unknown)
    }

    /// A missing token time falls back to the *entire* Whisper segment. Its
    /// start can precede words already spoken. Before sorting a transcript,
    /// constrain each such run between its reliable neighbors. Every word in
    /// the run keeps the same coarse bounds. Never interpolate word times.
    static func anchorFallbacks(_ tokens: inout [RecognizedToken]) {
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            guard token.timing == .segment, let start = token.startMS, let end = token.endMS,
                  start >= 0, end > start else {
                index += 1
                continue
            }
            let first = index
            repeat { index += 1 }
            while index < tokens.count && tokens[index].timing == .segment &&
                  tokens[index].startMS == start && tokens[index].endMS == end

            var lower = start
            var upper = end
            if first > 0, tokens[first - 1].timing == .word,
               let prior = tokens[first - 1].interval, prior.overlaps(start..<end) {
                lower = max(start, prior.upperBound)
            }
            if index < tokens.count, tokens[index].timing == .word,
               let next = tokens[index].interval, next.overlaps(start..<end) {
                upper = min(end, next.lowerBound)
            }
            guard lower != start || upper != end else { continue }
            for slot in first..<index {
                // If adjacent words touch, there is no defensible narrower
                // interval. Untimed words keep their original source slots.
                var bounded = word(tokens[slot].text, nil, lower < upper ? lower..<upper : nil)
                bounded.uncertainWording = tokens[slot].uncertainWording
                tokens[slot] = bounded
            }
        }
    }

    private static func isClosingPunctuation(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        switch scalar.properties.generalCategory {
        case .closePunctuation, .finalPunctuation, .otherPunctuation: return true
        default: return false
        }
    }
}
