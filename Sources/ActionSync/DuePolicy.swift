import Foundation

/// Parses complete deadlines in the meeting's calendar. The original wording
/// remains on ActionItem. A missing deadline is different from an unclear one.
public enum DuePolicy {
    public struct Resolution: Equatable, Sendable {
        public let dueDate: Date?
        public let dueHasTime: Bool
        public let needsReview: Bool

        static let unclear = Resolution(dueDate: nil, dueHasTime: false, needsReview: true)
    }

    private static let weekdays = [
        ["sunday", "ravivar", "raviwar", "ravivaar", "raviwaar", "रविवार"],
        ["monday", "somvar", "somwar", "somvaar", "somwaar", "सोमवार"],
        ["tuesday", "mangalvar", "mangalwar", "mangalvaar", "mangalwaar", "मंगलवार"],
        ["wednesday", "budhvar", "budhwar", "budhvaar", "budhwaar", "बुधवार"],
        ["thursday", "guruvar", "guruwar", "guruvaar", "guruwaar", "गुरुवार", "बृहस्पतिवार",
         "brihaspativar", "brihaspatiwar", "brihaspativaar", "brihaspatiwaar"],
        ["friday", "shukravar", "shukrawar", "shukravaar", "shukrawaar", "शुक्रवार"],
        ["saturday", "shanivar", "shaniwar", "shanivaar", "shaniwaar", "शनिवार"]
    ]
    private static let hours = [
        ["one", "ek", "एक"], ["two", "do", "दो"], ["three", "teen", "तीन"],
        ["four", "chaar", "char", "चार"], ["five", "paanch", "panch", "पाँच", "पांच"],
        ["six", "chhe", "chhah", "छह"], ["seven", "saat", "सात"], ["eight", "aath", "आठ"],
        ["nine", "nau", "नौ"], ["ten", "das", "दस"], ["eleven", "gyarah", "ग्यारह"],
        ["twelve", "baarah", "barah", "बारह"]
    ]

    /// Bare weekday means the first occurrence on or after the meeting day.
    /// "Next" requires a strictly later day. Never infer a day from a clock
    /// alone, AM/PM from "das baje", or a direction for "kal".
    public static func parse(_ dueText: String?, meetingDate: Date, timeZone: TimeZone?) -> Resolution {
        guard let dueText, !dueText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Resolution(dueDate: nil, dueHasTime: false, needsReview: false)
        }
        guard let timeZone else { return .unclear }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        var words = dueText.lowercased().split(whereSeparator: \.isWhitespace).map { part in
            // Only strip trailing punctuation. A leading dot can change a number.
            var word = String(part)
            while let last = word.last, ",.।".contains(last) { word.removeLast() }
            return word
        }[...]
        if words.first == "by" {
            words = words.dropFirst()
            // "by 10 am on Thursday" and "by Thursday 10 am" share a grammar.
            if let on = words.firstIndex(of: "on"), clock(words[..<on]) != nil {
                words = (Array(words[(on + 1)...]) + words[..<on])[...]
            }
        }
        if words.last == "tak" || words.last == "तक" { words = words.dropLast() }
        let next = words.first == "next"
        if next { words = words.dropFirst() }
        guard let dayWord = words.popFirst() else { return .unclear }
        let offset: Int
        if let index = weekdays.firstIndex(where: { $0.contains(dayWord) }) {
            let delta = (index + 1 - cal.component(.weekday, from: meetingDate) + 7) % 7
            offset = next && delta == 0 ? 7 : delta
        } else if !next && dayWord == "tomorrow" {
            offset = 1
        } else if !next && ["today", "aaj", "आज"].contains(dayWord) {
            offset = 0
        } else {
            return .unclear
        }
        guard let target = cal.date(byAdding: .day, value: offset, to: meetingDate) else { return .unclear }
        let day = cal.startOfDay(for: target)
        if words.first == "ko" || words.first == "को" { words = words.dropFirst() }
        if words.isEmpty { return Resolution(dueDate: day, dueHasTime: false, needsReview: false) }
        if words.first == "at" || words.first == "by" { words = words.dropFirst() }
        guard let (hour, minute) = clock(words) else { return .unclear }

        // Reject skipped and repeated wall times at DST transitions.
        let components = DateComponents(hour: hour, minute: minute, second: 0)
        func match(_ policy: Calendar.RepeatedTimePolicy) -> Date? {
            cal.nextDate(after: day.addingTimeInterval(-1), matching: components,
                         matchingPolicy: .strict, repeatedTimePolicy: policy)
        }
        guard let instant = match(.first), instant == match(.last),
              cal.isDate(instant, inSameDayAs: day), instant >= meetingDate else { return .unclear }
        return Resolution(dueDate: instant, dueHasTime: true, needsReview: false)
    }

    private static func clock(_ input: ArraySlice<String>) -> (Int, Int)? {
        var words = input
        let morning = ["subah", "सुबह", "morning"].contains(words.first ?? "")
        let evening = ["shaam", "sham", "शाम", "evening"].contains(words.first ?? "")
        if morning || evening { words = words.dropFirst() }
        if ["baje", "bajey", "बजे"].contains(words.last ?? "") { words = words.dropLast() }
        guard var value = words.popFirst() else { return nil }
        if let suffix = words.popFirst() {
            guard ["am", "pm", "a.m", "p.m"].contains(suffix), words.isEmpty else { return nil }
            value += suffix
        }
        value = value.replacingOccurrences(of: "a.m", with: "am").replacingOccurrences(of: "p.m", with: "pm")
        let am = value.hasSuffix("am"), pm = value.hasSuffix("pm")
        if am || pm {
            guard !morning && !evening else { return nil }
            value.removeLast(2)
        }
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count <= 2 else { return nil }
        func digits(_ field: Substring) -> Int? {
            guard (1...2).contains(field.count) else { return nil }
            var result = 0
            for digit in field {
                guard digit.isASCII || ("०"..."९").contains(digit),
                      let number = digit.wholeNumberValue else { return nil }
                result = result * 10 + number
            }
            return result
        }
        let minute = fields.count == 2 ? digits(fields[1]) : 0
        guard let minute, minute < 60, fields.count == 1 || fields[1].count == 2 else { return nil }
        let spoken = hours.firstIndex { $0.contains(value) }.map { $0 + 1 }
        guard let h = spoken ?? digits(fields[0]) else { return nil }
        if am || pm || morning || evening {
            guard (1...12).contains(h), !(morning && h == 12), !evening || (4...11).contains(h) else { return nil }
            return (h % 12 + (pm || evening ? 12 : 0), minute)
        }
        // Require explicit HH:mm for a clock without a meridiem.
        guard fields.count == 2, fields[0].count == 2, h < 24 else { return nil }
        return (h, minute)
    }
}
