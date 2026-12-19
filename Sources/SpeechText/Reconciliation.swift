import Foundation

/// Review evidence contains speech. Keep it in the meeting, out of diagnostics.
/// Empty ranges mark insertion/deletion points in the corresponding token array.
struct RecognitionDispute: Equatable, Sendable {
    enum Kind: Hashable, Sendable {
        case negation, weekday, time, number
        /// A possible task object, name or other changed content. No fixed
        /// object vocabulary or inference about which reading is correct.
        case content
    }

    let kinds: Set<Kind>
    let draftRange: Range<Int>
    let finalRange: Range<Int>
    let draft: [TimedToken]
    let final: [TimedToken]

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
    private typealias Kind = RecognitionDispute.Kind
    private static let negatives: Set<String> = [
        "na", "nahi", "nahin", "nhi", "मत", "न", "ना", "नहीं", "नही", "no", "not", "dont", "never",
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
                    result.insert(.content)
                }
            }
        }
        return result
    }

    /// Align comparison keys only. Group adjacent edits so a multi-token
    /// amount or a split word is reviewed with both complete readings.
    static func disputes(draft: [TimedToken], final: [TimedToken]) -> [RecognitionDispute] {
        func keys(_ tokens: [TimedToken]) -> [String] {
            tokens.map { token in
                let key = lexicalWords(token.text).joined(separator: " ")
                guard key.contains(where: \.isNumber) else { return key }
                // A changed currency, sign or percentage is review evidence
                // even when the digits themselves have not changed.
                let units = token.text.filter { "₹$£€¥%+−-".contains($0) }
                return units + key
            }
        }
        let before = keys(draft)
        let after = keys(final)
        var groups: [WordEdit] = []
        let edits = wordEdits(before, after) { i, j in
            guard let a = draft[i].interval, let b = final[j].interval else { return false }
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
        return groups.compactMap { edit in
            let kinds = classify(before, in: edit.source).union(classify(after, in: edit.target))
            guard !kinds.isEmpty else { return nil }
            return RecognitionDispute(kinds: kinds, draftRange: edit.source, finalRange: edit.target,
                                      draft: Array(draft[edit.source]), final: Array(final[edit.target]))
        }
    }
}

extension CaptionAssembler {
    /// Review the last complete preview once, then publish the unmodified
    /// final decode. Nil means the session already received its final result.
    mutating func reconcile(final: [TimedToken]) -> [RecognitionDispute]? {
        guard !isFinal else { return nil }
        let evidence = RecognitionReview.disputes(draft: words, final: final)
        finalize(final)
        return evidence
    }
}
