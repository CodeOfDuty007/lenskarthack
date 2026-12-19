import Foundation
import MeetingContract

/// Review evidence contains speech. Keep it in the meeting, out of diagnostics.
/// Empty ranges mark insertion/deletion points in the corresponding token array.
struct RecognitionChange: Equatable, Sendable {
    typealias Kind = RecognitionDispute.Category

    let kinds: Set<Kind>
    let draftRange: Range<Int>
    let finalRange: Range<Int>
    let draft: [RecognizedToken]
    let final: [RecognizedToken]

    /// Union of available source intervals. If neither reading has timing,
    /// only the token ranges are known.
    var audioSpan: Range<Int>? {
        let spans = (draft + final).compactMap(\.interval)
        guard let start = spans.map(\.lowerBound).min(), let end = spans.map(\.upperBound).max()
        else { return nil }
        return start..<end
    }
}

enum RecognitionReview {
    private typealias Kind = RecognitionChange.Kind
    private static let negatives: Set<String> = [
        "na", "nahi", "nahin", "nhi", "mat", "मत", "न", "ना", "नहीं", "नही", "no", "not", "dont", "never",
        "cant", "wont", "isnt", "didnt", "wouldnt", "couldnt", "shouldnt", "doesnt", "wasnt", "arent"
    ]
    private static let weekdays: Set<String> = [
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "सोमवार", "मंगलवार", "बुधवार", "गुरुवार", "बृहस्पतिवार", "शुक्रवार", "शनिवार", "रविवार",
        "somvar", "mangalvar", "budhvar", "guruvar", "brihaspativar",
        "shukravar", "shukrvar", "shanivar", "ravivar", "itvar", "इतवार"
    ]
    private static let timeWords: Set<String> = [
        "am", "pm", "oclock", "noon", "midnight", "morning", "afternoon",
        "evening", "night", "hour", "hours", "minute", "minutes", "today", "tomorrow",
        "subah", "dopahar", "dopahr", "shaam", "sham", "raat", "baje", "bajey", "baj",
        "saadhe", "sadhe", "sava", "sawa", "paune", "kal", "aaj", "parson",
        "सुबह", "दोपहर", "शाम", "रात", "बजे", "बज", "साढ़े", "सवा", "पौने", "कल", "आज", "परसों"
    ]
    private static let englishNumbers: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
        "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen",
        "seventeen", "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty",
        "sixty", "seventy", "eighty", "ninety", "hundred", "thousand", "million", "billion"
    ]

    private static func isTime(_ key: String) -> Bool {
        let compact = key.replacingOccurrences(of: " ", with: "")
        return timeWords.contains(compact) || compact.contains(":") ||
            (compact.first?.isNumber == true && (compact.hasSuffix("am") || compact.hasSuffix("pm")))
    }

    private static func classify(_ keys: [String], in range: Range<Int>) -> Set<Kind> {
        var result: Set<Kind> = []
        for index in range {
            let key = keys[index]
            if isTime(key) { result.insert(.time) }
            for part in key.split(separator: " ") {
                let word = String(part)
                let day = word.replacingOccurrences(of: "w", with: "v")
                    .replacingOccurrences(of: "aa", with: "a")
                if negatives.contains(word) {
                    result.insert(.negation)
                } else if weekdays.contains(word) || weekdays.contains(day) {
                    result.insert(.weekday)
                } else if word.contains(where: \.isNumber) || englishNumbers.contains(word)
                            || WordErrorScorer.cardinals[word] != nil || WordErrorScorer.scales[word] != nil {
                    result.insert(.number)
                    if (index > 0 && isTime(keys[index - 1])) ||
                        (index + 1 < keys.count && isTime(keys[index + 1])) {
                        result.insert(.time)
                    }
                } else if !isTime(key) && !["uh", "um", "umm", "erm"].contains(word) {
                    result.insert(.objectWord)
                }
            }
        }
        return result
    }

    /// Align comparison keys only. Group adjacent edits so a multi-token
    /// amount or a split word is reviewed with both complete readings.
    static func disputes(draft: [RecognizedToken], final: [RecognizedToken]) -> [RecognitionChange] {
        disputes(draft: draft, final: final, checkCancellation: {})
    }

    static func disputes(draft: [RecognizedToken], final: [RecognizedToken],
                         checkCancellation: () throws -> Void) rethrows -> [RecognitionChange] {
        try checkCancellation()
        // Align a numeric expression as one unit. Boundaries translate each
        // edit back to the original tokens, including separately emitted signs.
        func keys(_ tokens: [RecognizedToken]) -> ([String], [Int]) {
            let parts = tokens.map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            var keys: [String] = []
            var offsets = [0]
            var i = 0
            while i < parts.count {
                var number = i
                while number < parts.count && isAmountPrefix(parts[number]) { number += 1 }
                if number < parts.count && parts[number].contains(where: \.isNumber) {
                    var end = number + 1
                    if end < parts.count, parts[end].count == 1, let c = parts[end].first,
                       c == "%" || isCurrencySymbol(c) { end += 1 }
                    let text = parts[i..<end].joined()
                    keys.append(lexicalWords(text).joined(separator: " "))
                    i = end
                } else {
                    keys.append(lexicalWords(parts[i]).joined(separator: " "))
                    i += 1
                }
                offsets.append(i)
            }
            return (keys, offsets)
        }
        let (before, source) = keys(draft)
        let (after, target) = keys(final)
        var groups: [WordEdit] = []
        let edits = try wordEdits(before, after, checkCancellation: checkCancellation) { i, j in
            guard let a = draft[source[i]].interval, let b = final[target[j]].interval else { return false }
            return a.overlaps(b)
        }
        for edit in edits {
            if let last = groups.last, last.source.upperBound == edit.source.lowerBound,
               last.target.upperBound == edit.target.lowerBound {
                groups[groups.count - 1] = WordEdit(source: last.source.lowerBound..<edit.source.upperBound,
                                                    target: last.target.lowerBound..<edit.target.upperBound)
            } else {
                groups.append(edit)
            }
        }
        return try groups.compactMap { edit in
            try checkCancellation()
            let kinds = classify(before, in: edit.source).union(classify(after, in: edit.target))
            guard !kinds.isEmpty else { return nil }
            let a = source[edit.source.lowerBound]..<source[edit.source.upperBound]
            let b = target[edit.target.lowerBound]..<target[edit.target.upperBound]
            return RecognitionChange(kinds: kinds, draftRange: a, finalRange: b,
                                     draft: Array(draft[a]), final: Array(final[b]))
        }
    }
}
