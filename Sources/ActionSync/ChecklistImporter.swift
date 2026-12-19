import Foundation

/// One accepted summary, including revisions whose last task was dropped.
/// Keep the envelope when upserting so an empty revision can retire old items.
public struct ChecklistImport: Sendable {
    public let meetingID: String
    public let summaryRevision: Int
    public let timeZone: TimeZone?
    public let items: [ActionItem]
}

/// Read-only adapter for BuddyMeetings. Never decodes original rows, overview,
/// wording corrections, audio or model output outside the current summary.
public enum ChecklistImporter {
    public struct Scan: Sendable {
        public let meetings: [ChecklistImport]
        /// Unreadable or malformed files. Missing or stale summaries are skipped.
        public let failedFileCount: Int
    }

    private struct Record: Decodable {
        let id: String?
        let date: Date?
        let timeZone: String?
        let revision: Int?
        let summaryRevision: Int?
        let isPartial: Bool?
        let summary: Summary?
        let changes: [Change]?
        let knownSpeakerIDs: [String]?
        let summarySources: [[String]]?
    }
    private struct Change: Decodable {
        // Swift's synthesized encoding of ReviewRecord.Change.alias(String, String).
        struct Alias: Decodable { let _0: String; let _1: String }
        let alias: Alias?
    }
    private struct Summary: Decodable {
        let items: [Entry]?
    }
    private struct Entry: Decodable {
        let category: String?
        let text: String?
        let namedOwner: String?
        let owner: String?
        let due: String?
        let evidence: [Int]?
        let review: Bool?
        let dateNeedsReview: Bool?
    }

    /// B uses the default JSONEncoder date representation (seconds since
    /// 2001-01-01 UTC). ISO 8601 is also accepted for exported fixtures.
    public static func decode(_ data: Data, fallbackTimeZone: TimeZone? = nil,
                              now: Date = Date()) throws -> ChecklistImport? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self) {
                return Date(timeIntervalSinceReferenceDate: seconds)
            }
            if let date = ISO8601DateFormatter().date(from: try value.decode(String.self)) { return date }
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid meeting date")
        }
        let record = try decoder.decode(Record.self, from: data)
        // Incomplete records cannot supply a stable identity or date anchor.
        // Never invent either, or treat a missing items field as an empty revision.
        guard let id = record.id, !id.isEmpty, let date = record.date,
              let entries = record.summary?.items, record.isPartial != true else { return nil }
        let revision = record.summaryRevision ?? record.revision ?? 0
        guard revision >= 0, record.revision == nil || revision == record.revision else { return nil }
        let zone = record.timeZone.map { TimeZone(identifier: $0) } ?? fallbackTimeZone
        var aliases: [String: String] = [:]
        for change in record.changes ?? [] {
            if let alias = change.alias { aliases[alias._0] = alias._1 }
        }
        // B's owner field identifies a voice. Only an explicit third-party name
        // or a saved human alias can become an exportable owner.
        var ids = Set(record.knownSpeakerIDs ?? [])
        ids.formUnion(aliases.keys)
        ids.formUnion(entries.compactMap(\.owner))
        func name(_ entry: Entry) -> String? {
            let candidate = entry.namedOwner ?? entry.owner.flatMap { aliases[$0] }
            guard let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !value.isEmpty, !ids.contains(value) else { return nil }
            return value
        }
        let title = ["decision", "task"].compactMap { kind in
            entries.first { $0.category?.lowercased() == kind && $0.review != true &&
                $0.dateNeedsReview != true && $0.text?.isEmpty == false }?.text
        }.first ?? "Meeting"
        let items = entries.enumerated().compactMap { index, entry -> ActionItem? in
            guard let category = entry.category, let kind = ActionKind(rawValue: category.lowercased()),
                  let text = entry.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return nil }
            let itemID = "\(id)#\(revision)#\(index)#\(fingerprint(text))"
            let owner = name(entry)
            let unresolved = (entry.owner != nil || entry.namedOwner != nil) && owner == nil
            let due = DuePolicy.parse(entry.due, meetingDate: date, timeZone: zone)
            let disputedDate = entry.dateNeedsReview == true
            var evidence = (entry.evidence ?? []).filter { $0 > 0 }.map(String.init)
            if evidence.isEmpty, let sources = record.summarySources, sources.indices.contains(index) {
                evidence = sources[index]
            }
            return ActionItem(id: itemID, meetingID: id, meetingTitle: String(title.prefix(100)),
                              meetingDate: date, summaryRevision: revision, kind: kind,
                              text: text, owner: owner, dueText: entry.due,
                              dueDate: disputedDate ? nil : due.dueDate,
                              dueHasTime: !disputedDate && due.dueHasTime,
                              needsReview: entry.review == true || disputedDate || due.needsReview || unresolved,
                              evidence: evidence, updatedAt: now)
        }
        return ChecklistImport(meetingID: id, summaryRevision: revision, timeZone: zone, items: items)
    }

    /// FNV-1a over the exact UTF-8 bytes. Swift's Hasher changes between launches.
    private static func fingerprint(_ text: String) -> String {
        let hash = text.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        return String(hash, radix: 16)
    }

    /// A missing directory is normal before the first save. Report corrupt files
    /// by count only and continue importing other records without modifying them.
    public static func scan(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("BuddyMeetings"),
                            fallbackTimeZone: TimeZone? = nil, now: Date = Date()) throws -> Scan {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: .skipsHiddenFiles)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return Scan(meetings: [], failedFileCount: 0)
        }
        var meetings: [ChecklistImport] = []
        var failures = 0
        for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where file.pathExtension.lowercased() == "json" {
            do {
                let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true else { continue }
                if let meeting = try decode(Data(contentsOf: file), fallbackTimeZone: fallbackTimeZone, now: now) {
                    meetings.append(meeting)
                }
            } catch { failures += 1 }
        }
        return Scan(meetings: meetings, failedFileCount: failures)
    }
}
