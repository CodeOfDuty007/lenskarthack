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
        self.person = person.flatMap { $0.isEmpty || $0 == "?" ? nil : $0 } ?? "?"
        self.sourceSpeakerID = sourceSpeakerID ?? (self.person == "?" ? nil : self.person)
        self.firstPass = firstPass
        self.overlap = overlap
        self.uncertainWords = uncertainWords
        self.reviewReason = reviewReason
        self.wordIDs = wordIDs
    }

    var voiceUnclear: Bool {
        person == "?" || (!speakerConfirmed && (overlap || (firstPass != nil && firstPass != person)))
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
        case speaker(Int, String)
        case wording(Int, String)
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

    var item: MeetingListItem {
        let heading = original.first(where: { !$0.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty })?.text ?? "Meeting"
        return MeetingListItem(id:id, date:date, duration:duration,
                               title:String(heading.prefix(64)), isPartial:isPartial)
    }

    var view: (lines:[ReviewLine], names:[String:String], edited:Set<Int>) {
        var rows = original
        var names = [String:String]()
        for change in changes {
            switch change {
            case let .alias(id,value): names[id] = value
            case let .speaker(i,value):
                guard rows.indices.contains(i) else { continue }
                rows[i].person = value
                rows[i].firstPass = nil
                rows[i].speakerConfirmed = value != "?"
                rows[i].reviewReason = value == "?" ? "Speaker unconfirmed" : nil
            case let .wording(i,text):
                guard rows.indices.contains(i) else { continue }
                rows[i].text = text
                rows[i].uncertainWords = false
            }
        }
        let edited = Set(rows.indices.filter { rows[$0] != original[$0] }.map { $0+1 })
        return (rows,names,edited)
    }
    var validated: MeetingSummary? {
        guard !original.isEmpty, let summary, summaryRevision == revision, summary.items.count == summarySources.count,
              let refs = summary.citedRows, refs.allSatisfy({ (1...original.count).contains($0) }),
              refs.map({ original[$0-1].id }) == overviewSources else { return nil }
        for (entry, refs) in zip(summary.items,summarySources) {
            guard !entry.evidence.isEmpty,
                  entry.evidence.allSatisfy({ (1...original.count).contains($0) }),
                  entry.evidence.map({ original[$0-1].id }) == refs else { return nil }
        }
        return summary
    }
}

/// Only the local review record is serializable. PCM, voice features and transient
/// drafts have no field in it. Files are replaced atomically and named by UUID.
struct MeetingHistory {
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
    func save(_ record: ReviewRecord) throws {
        try ensureDirectory()
        let data = try JSONEncoder().encode(record)
        #if os(iOS)
        try data.write(to:file(record.id),options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:file(record.id),options:[.atomic])
        #endif
    }
    func load(_ id: UUID) throws -> ReviewRecord {
        let record = try JSONDecoder().decode(ReviewRecord.self,from:Data(contentsOf:file(id)))
        guard record.id == id, !record.original.isEmpty,
              Set(record.original.map(\.id)).count == record.original.count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return record
    }
    func recent() throws -> (items:[MeetingListItem], unreadable:Int) {
        guard FileManager.default.fileExists(atPath:directory.path) else { return ([],0) }
        let urls = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        var errors = 0
        let items = urls.compactMap { url -> MeetingListItem? in
            guard url.pathExtension == "json", let id = UUID(uuidString:url.deletingPathExtension().lastPathComponent) else { return nil }
            do { return try load(id).item } catch { errors += 1; return nil }
        }
        return (items.sorted { $0.date > $1.date },errors)
    }
    func remove(_ id: UUID) throws {
        let url = file(id)
        if FileManager.default.fileExists(atPath:url.path) { try FileManager.default.removeItem(at:url) }
    }
}
