import Foundation

/// A display row scoped to a single meeting. Source identifiers come from the injected session.
/// All edits are overlays. An unresolved speaker never becomes a person by proximity.
struct ReviewLine: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let start: Double
    let end: Double
    let timingKnown: Bool
    let sourceSpeakerID: String?
    let overlap: Bool
    let wordIDs: [String]
    var speakerConfirmed = false
    var text: String
    var person: String
    var firstPass: String?
    var uncertainWords: Bool
    var reviewReason: String?

    init(id: String, start: Double?, end: Double?, text: String, person: String?,
         sourceSpeakerID: String? = nil, firstPass: String? = nil, overlap: Bool = false,
         uncertainWords: Bool = false, reviewReason: String? = nil, wordIDs: [String] = []) {
        self.id = id
        let valid = (start?.isFinite == true && end?.isFinite == true && (start ?? -1) >= 0 && (end ?? 0) > (start ?? 0))
        self.start = valid ? (start ?? 0) : 0
        self.end = valid ? (end ?? 0) : 0
        self.timingKnown = valid
        self.text = text
        // A may supply an opaque ID alongside a legacy display letter. A missing
        // speaker stays unresolved even if there is a provisional candidate.
        let reported = Self.identity(person)
        self.sourceSpeakerID = Self.identity(sourceSpeakerID) ?? reported
        self.person = reported == nil ? "?" : (self.sourceSpeakerID ?? "?")
        self.firstPass = firstPass != nil && firstPass == reported ? self.person : firstPass
        self.overlap = overlap
        self.uncertainWords = uncertainWords
        self.reviewReason = reviewReason
        self.wordIDs = wordIDs
    }

    static func identity(_ key: String?) -> String? {
        guard let key, !key.isEmpty, key.trimmingCharacters(in:.whitespacesAndNewlines) == key,
              key.rangeOfCharacter(from:.controlCharacters) == nil,
              !["?", "unknown", "unresolved"].contains(key.lowercased()) else { return nil }
        return key
    }

    var voiceUnclear: Bool {
        Self.identity(person) == nil || (!speakerConfirmed && (overlap || (firstPass != nil && firstPass != person)))
    }

    /// Keep untimed rows in their source slots and equal starts in emission order.
    /// Only known starts are sorted. Order becomes immutable before assigning note IDs.
    static func timeline(_ rows: [ReviewLine]) -> [ReviewLine] {
        let timed = rows.enumerated().filter { $0.element.timingKnown }.sorted {
            $0.element.start == $1.element.start ? $0.offset < $1.offset : $0.element.start < $1.element.start
        }
        var next = timed.makeIterator()
        return rows.map { $0.timingKnown ? (next.next()?.element ?? $0) : $0 }
    }

    static func turns(_ rows: [ReviewLine]) -> [LocalBrief.Turn] {
        rows.enumerated().map { i, row in
            LocalBrief.Turn(id:i+1, speaker:row.voiceUnclear ? nil : row.person, text:row.text,
                            uncertainSpeaker:row.voiceUnclear, uncertainWords:row.uncertainWords)
        }
    }
}

struct MeetingListItem: Identifiable, Equatable {
    let id: UUID
    let date: Date
    let duration: Double
    let title: String
    let isPartial: Bool
}

/// A revision identifies the exact accepted source and its aliases. Undo removes
/// the most recent overlay, then advances the clock so stale generation cannot win.
struct ReviewRecord: Codable, Sendable {
    enum Change: Codable, Sendable {
        case alias(String, String)
        case turnVoice(String, String)
        case turnText(String, String)
        // Older records used immutable row positions. Continue reading those overlays.
        case speaker(Int, String)
        case wording(Int, String)
    }

    struct SourceRevision: Codable, Sendable, Equatable {
        let meeting: UUID
        let input: String
        let revision: Int
    }
    let id: UUID
    let date: Date
    let timeZone: String
    let duration: Double
    let expected: Int
    let original: [ReviewLine]
    let isPartial: Bool
    let gaps: [String]
    let configuration: String
    let inputRevision: String
    var measurements: [String]
    var firstDraft: Double?
    var labelled: Double?
    var changes: [Change] = []
    var revision = 0
    var summaryRevision: Int?
    var summary: MeetingSummary?
    var notesState: String = ""
    var notesEngine: String?
    var summarySources: [[String]] = []
    var overviewSources: [String] = []
    var originalNotes: MeetingSummary?
    var originalStatus: String?
    var knownSpeakerIDs: [String]?
    var notesSource: SourceRevision?
    var visibleElapsed: Double?
    // The last file this controller actually read or wrote. Every write gets
    // a new token, even when only the notes or a measurement have changed.
    var storageVersion: UUID?

    var sourceRevision: SourceRevision {
        SourceRevision(meeting:id, input:inputRevision, revision:revision)
    }

    var speakerIDs: [String] {
        var seen = Set<String>()
        // Pre-handoff diagnostic records carried only a fixed expected count.
        // New hosts always save an explicit array, including an empty one.
        let legacy = expected == 3 ? ["A","B","C"] : (expected == 2 ? ["A","B"] : [])
        let candidates = original.map(\.person) + (knownSpeakerIDs ?? legacy)
        return candidates.compactMap(ReviewLine.identity).filter { seen.insert($0).inserted }
    }

    mutating func discardCurrentNotes() {
        summary = nil
        summarySources = []
        overviewSources = []
        summaryRevision = nil
        notesSource = nil
        notesEngine = nil
    }

    var item: MeetingListItem {
        let heading = original.first(where: { !$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty })?.text ?? "Meeting"
        return MeetingListItem(id:id, date:date, duration:duration,
                               title:String(heading.prefix(64)), isPartial:isPartial)
    }

    var view: (lines:[ReviewLine], names:[String:String], edited:Set<Int>) {
        var rows = original
        let locations = Dictionary(rows.enumerated().map { ($0.element.id, $0.offset) },
                                   uniquingKeysWith: { first, _ in first })
        var names = [String:String]()
        func assign(_ i: Int?, _ value: String) {
            guard let i, rows.indices.contains(i) else { return }
            rows[i].person = value
            rows[i].firstPass = nil
            rows[i].speakerConfirmed = value != "?"
            if !rows[i].uncertainWords {
                rows[i].reviewReason = value == "?" ? "Speaker unconfirmed" : nil
            }
        }
        func wording(_ i: Int?, _ text: String) {
            guard let i, rows.indices.contains(i) else { return }
            rows[i].text = text
            rows[i].uncertainWords = false
            rows[i].reviewReason = rows[i].voiceUnclear ? "Speaker unconfirmed" : nil
        }
        for change in changes {
            switch change {
            case let .alias(id,value): names[id] = value
            case let .turnVoice(id,value): assign(locations[id],value)
            case let .turnText(id,text): wording(locations[id],text)
            case let .speaker(i,value): assign(i,value)
            case let .wording(i,text): wording(i,text)
            }
        }
        let edited = Set(rows.indices.filter { rows[$0] != original[$0] }.map { $0+1 })
        return (rows,names,edited)
    }

    /// A displayed card resolves to this meeting, transcript version and exact
    /// stable turn IDs. A review index alone never proves a source's identity.
    var validated: MeetingSummary? {
        guard !isPartial, gaps.isEmpty, !original.isEmpty, let summary,
              notesSource == sourceRevision, summaryRevision == revision,
              summary.items.count == summarySources.count,
              let refs = summary.citedRows, refs.allSatisfy({ (1...original.count).contains($0) }),
              refs.map({ original[$0-1].id }) == overviewSources else { return nil }
        for (entry, refs) in zip(summary.items,summarySources) {
            guard !entry.evidence.isEmpty, Set(entry.evidence).count == entry.evidence.count,
                  entry.evidence.allSatisfy({ (1...original.count).contains($0) }),
                  entry.evidence.map({ original[$0-1].id }) == refs else { return nil }
        }
        return summary
    }

    /// Fail closed on corrupted evidence but preserve the original transcript.
    /// The update path performs the same semantic validation before publishing.
    mutating func checkStoredNotes() {
        if let baseline = originalNotes {
            originalNotes = LocalBrief.validated(baseline, against:ReviewLine.turns(original))
            if originalNotes == nil {
                originalStatus = nil
                visibleElapsed = nil
            }
        }
        guard summary != nil else { return }
        guard let linked = validated,
              let reviewed = LocalBrief.validated(linked, against:ReviewLine.turns(view.lines)) else {
            discardCurrentNotes()
            notesState = "Notes unavailable. Retry on this device."
            return
        }
        summary = reviewed
    }

}

/// Only the local review record is serializable. PCM, voice features and transient
/// drafts have no field in it. Files are replaced atomically and named by UUID.
struct MeetingHistory {
    enum Conflict: Error { case deleted, changed }
    // Compare and replace, and deletion, are one operation across all
    // controllers in this app. Nothing is stored alongside the meeting file.
    private static let writer = NSLock()
    let directory: URL
    init(directory: URL = URL.applicationSupportDirectory.appending(path:"BuddyMeetings", directoryHint:.isDirectory)) {
        self.directory = directory
    }
    private func file(_ id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("json")
    }
    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        var target = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try target.setResourceValues(flags)
    }
    func save(_ record: inout ReviewRecord) throws {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        try ensureDirectory()
        let current: ReviewRecord?
        do { current = try read(record.id) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            current = nil
        }
        // A failed first save may still create a file. A previously persisted
        // record is only allowed to replace the exact version it came from.
        if let current {
            guard current.storageVersion == record.storageVersion,
                  current.inputRevision == record.inputRevision, current.revision <= record.revision
            else { throw Conflict.changed }
        } else if record.storageVersion != nil { throw Conflict.deleted }
        guard record.summary == nil || record.validated != nil else { throw CocoaError(.fileWriteUnknown) }
        var next = record
        next.storageVersion = UUID()
        let data = try JSONEncoder().encode(next)
        var target = file(record.id)
        #if os(iOS)
        try data.write(to:target,options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:target,options:[.atomic])
        #endif
        // The atomic write succeeded. Even if setting the backup flag needs
        // another attempt, retry against this version rather than the old one.
        record.storageVersion = next.storageVersion
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try target.setResourceValues(flags)
    }
    private func read(_ id: UUID) throws -> ReviewRecord {
        var record = try JSONDecoder().decode(ReviewRecord.self,from:Data(contentsOf:file(id)))
        // Old JSON has no token. Such files still count as previously saved.
        if record.storageVersion == nil { record.storageVersion = id }
        guard record.id == id, !record.original.isEmpty, record.duration.isFinite, record.duration >= 0,
              record.revision >= record.changes.count, record.revision < Int.max,
              !record.original.contains(where:{ $0.id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }),
              Set(record.original.map(\.id)).count == record.original.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return record
    }
    func load(_ id: UUID) throws -> ReviewRecord {
        var record = try read(id)
        record.checkStoredNotes()
        return record
    }
    func recent() throws -> (items:[MeetingListItem], unreadable:Int) {
        guard FileManager.default.fileExists(atPath:directory.path) else { return ([],0) }
        let urls = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        var errors = 0
        let items = urls.compactMap { url -> MeetingListItem? in
            guard url.pathExtension == "json", let id = UUID(uuidString:url.deletingPathExtension().lastPathComponent) else { return nil }
            do { return try read(id).item } catch { errors += 1; return nil }
        }
        return (items.sorted { $0.date > $1.date },errors)
    }
    func remove(_ id: UUID) throws {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        let url = file(id)
        if FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
    }
}
