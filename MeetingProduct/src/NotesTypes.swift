import Foundation

struct SummaryEntry: Codable, Sendable, Equatable {
    var category: String
    var text: String
    var owner: String?
    var due: String?
    /// One-based, stable references to the transcript. A correction never reorders rows.
    var evidence: [Int]
    var review: Bool
    /// True only when a stated deadline is disputed. Nil preserves earlier records.
    var dateNeedsReview: Bool? = nil
    /// Explicit named third parties are independent of meeting-local voice IDs and aliases.
    var namedOwner: String? = nil
}

struct MeetingSummary: Codable, Sendable, Equatable {
    var overview: String
    var items: [SummaryEntry]
}

extension MeetingSummary {
    /// Local generators only emit bracketed, one-based citations at the end.
    /// A plain, clearly identified excerpt has no overview references.
    var citedRows: [Int]? {
        let tokens = overview.split(whereSeparator:\.isWhitespace)
        var ids = [Int]()
        for word in tokens.reversed() {
            if word.first != "[" && word.last != "]" { break }
            guard word.first == "[", word.last == "]", let value = Int(word.dropFirst().dropLast()), value > 0 else { return nil }
            ids.insert(value,at:0)
        }
        if tokens.dropLast(ids.count).contains(where: { $0.contains("[") || $0.contains("]") }) { return nil }
        guard ids.count < tokens.count, ids.count <= 5, Set(ids).count == ids.count else { return nil }
        return ids
    }
}

extension MeetingSummary {
    /// The citations are navigable metadata, not part of the searchable words.
    var plainOverview: String? {
        guard let ids = citedRows, !ids.isEmpty else { return nil }
        return overview.split(whereSeparator: \.isWhitespace).dropLast(ids.count).joined(separator: " ")
    }
}
