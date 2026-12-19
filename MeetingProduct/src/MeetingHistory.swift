import Foundation

/// Private disagreement evidence only. A reading is never a transcript turn
/// or a source of speaker identity. The app stores it in the protected record.
struct SpeechReview: Identifiable, Codable, Sendable, Equatable {
    let id: String
    let category: String
    let startMS: Int?
    let endMS: Int?
    let draft: String
    let final: String
    let nearby: [String]

    /// Navigation is never attribution. Only the existence of a dispute,
    /// stable references and a usable recheck window affect uncertainty.
    /// Neither private reading is consumed by the notes engine or search.
    static func flagged(_ rows: [ReviewLine], pending: [SpeechReview]) -> [ReviewLine] {
        guard !pending.isEmpty else { return rows }
        let ids = Set(rows.map(\.id))
        var held = Set<String>()
        for item in pending {
            var affected = ids.intersection(item.nearby)
            if affected.isEmpty, let start = item.startMS, let end = item.endMS,
               start >= 0, end > start {
                affected = Set(rows.compactMap { row in
                    guard row.timingKnown, row.start < Double(end)/1000,
                          row.end > Double(start)/1000 else { return nil }
                    return row.id
                })
            }
            // Without a reliable location there is no defensible choice of
            // speaker or sentence. Preserve every word but withhold certainty.
            if affected.isEmpty { held = ids; break }
            held.formUnion(affected)
        }
        return rows.map { original in
            guard held.contains(original.id) else { return original }
            var row = original
            row.uncertainWords = true
            if row.reviewReason?.isEmpty != false { row.reviewReason = "Check disputed wording" }
            return row
        }
    }

    static func validIDs(_ items: [SpeechReview]) -> Bool {
        Set(items.map(\.id)).count == items.count &&
            items.allSatisfy { !$0.id.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty }
    }
}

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
            // Wording disputes block first-person commitment attribution
            // without changing the transcript's original voice assignment.
            LocalBrief.Turn(id:i+1, speaker:(row.voiceUnclear || row.uncertainWords) ? nil : row.person,
                            text:row.text, uncertainSpeaker:row.voiceUnclear, uncertainWords:row.uncertainWords)
        }
    }
}

struct MeetingListItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let date: Date
    let duration: Double
    let title: String
    let isPartial: Bool
    var preview = ""
    var timeZone = ""
    var speakerCount = 0
}

/// A revision identifies the exact accepted source and its aliases. Undo removes
/// the most recent overlay, then advances the clock so stale generation cannot win.
struct ReviewRecord: Codable, Sendable {
    enum Change: Codable, Sendable {
        case alias(String, String)
        case turnVoice(String, String)
        case turnText(String, String)
        case confirmReview(String)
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
    /// Optional for JSON written before v1.2. Preserve original readings for undo.
    var reviewItems: [SpeechReview]?

    var pendingReviews: [SpeechReview] {
        let confirmed = Set(changes.compactMap { change -> String? in
            if case .confirmReview(let id) = change { return id }
            return nil
        })
        return (reviewItems ?? []).filter { !confirmed.contains($0.id) }
    }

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
        let rows = view.lines
        // The opening turns can contain a rejected proposal or a superseded due
        // date. Keep them searchable only as words people actually said.
        let notes = validated
        func isClear(_ refs: [Int]) -> Bool {
            !refs.isEmpty && refs.allSatisfy { index in
                guard rows.indices.contains(index - 1) else { return false }
                let line = rows[index-1]
                return !line.uncertainWords && !line.voiceUnclear &&
                    (line.reviewReason?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ?? true)
            }
        }
        let accepted = (notes?.items ?? []).filter {
            !isPartial && !$0.review && $0.dateNeedsReview != true && isClear($0.evidence)
        }
        let decision = accepted.first { $0.category.lowercased() == "decision" }
        let tasks = accepted.filter { $0.category.lowercased() == "task" }
        let title = decision?.text ?? tasks.first?.text ??
            LocalBrief.cardQuestion(ReviewLine.turns(Array(rows.prefix(12)))) ?? "Meeting"
        let citations = notes?.citedRows ?? []
        let blocked = Set((notes?.items ?? []).filter { $0.review || $0.dateNeedsReview == true }
                           .flatMap(\.evidence))
        let usable = !isPartial && isClear(citations) && blocked.isDisjoint(with:citations)
        let overview = usable ? notes?.plainOverview : nil
        let preview: String
        if let overview, !overview.isEmpty && overview != title {
            preview = overview
        } else if let next = tasks.first(where: { $0.text != title }) {
            preview = next.text
        } else if !blocked.isEmpty {
            preview = "Needs review"
        } else if notes == nil {
            preview = "Open transcript"
        } else {
            preview = ""
        }
        return MeetingListItem(id:id, date:date, duration:duration,
            title:String(title.prefix(100)), isPartial:isPartial,
            preview:String(preview.prefix(220)), timeZone:timeZone,
            speakerCount:Set(rows.filter { !$0.voiceUnclear }.map(\.person)).count)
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
            case .confirmReview: break
            case let .speaker(i,value): assign(i,value)
            case let .wording(i,text): wording(i,text)
            }
        }
        let edited = Set(rows.indices.filter { rows[$0] != original[$0] }.map { $0+1 })
        return (SpeechReview.flagged(rows,pending:pendingReviews),names,edited)
    }

    /// A displayed card resolves to this meeting, transcript version and exact
    /// stable turn IDs. A review index alone never proves a source's identity.
    private var linkedSummary: MeetingSummary? {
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

    /// A commitment can also cite a disputed question or a correction.
    /// Keep the verified reconciliation for local replay. On every outward
    /// surface, withhold the attribution and date of the entire affected card.
    var validated: MeetingSummary? {
        guard var result = linkedSummary else { return nil }
        let disputed = Set(view.lines.enumerated().compactMap { $0.element.uncertainWords ? $0.offset + 1 : nil })
        guard !disputed.isEmpty else { return result }
        for i in result.items.indices where !disputed.isDisjoint(with:result.items[i].evidence) {
            result.items[i].review = true
            result.items[i].owner = nil
            result.items[i].namedOwner = nil
            if result.items[i].due != nil { result.items[i].dateNeedsReview = true }
            result.items[i].due = nil
            if result.items[i].category == "decision" { result.items[i].category = "review" }
        }
        return result
    }

    /// Fail closed on corrupted evidence but preserve the original transcript.
    /// The update path performs the same semantic validation before publishing.
    mutating func checkStoredNotes() {
        if let baseline = originalNotes {
            let initial = SpeechReview.flagged(original,pending:reviewItems ?? [])
            originalNotes = LocalBrief.validated(baseline, against:ReviewLine.turns(initial))
            if originalNotes == nil {
                originalStatus = nil
                visibleElapsed = nil
            }
        }
        guard summary != nil else { return }
        // Most reopened meetings still hold their initial machine output.
        // Its semantic check above also covers the unchanged current text.
        if changes.isEmpty, let originalNotes, linkedSummary == originalNotes { return }
        guard let linked = linkedSummary,
              let reviewed = LocalBrief.validated(linked, against:ReviewLine.turns(view.lines)) else {
            discardCurrentNotes()
            notesState = "Notes unavailable. Retry on this device."
            return
        }
        summary = reviewed
    }

}

/// Only the local review record is serializable. PCM, voice features and the
/// rolling preview are excluded. Private dispute excerpts live in this same
/// protected file and disappear on deletion. Each file is replaced atomically.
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
              SpeechReview.validIDs(record.reviewItems ?? []),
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
        let result = try records()
        return (result.items.map(\.item), result.unreadable)
    }
    func records() throws -> (items:[ReviewRecord], unreadable:Int) {
        guard FileManager.default.fileExists(atPath:directory.path) else { return ([],0) }
        let urls = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        var errors = 0
        let items = urls.compactMap { url -> ReviewRecord? in
            guard url.pathExtension == "json", let id = UUID(uuidString:url.deletingPathExtension().lastPathComponent) else { return nil }
            do { return try load(id) } catch { errors += 1; return nil }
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

enum MeetingSearchKind: String, CaseIterable, Identifiable, Sendable {
    case all, meetings, people, notes, actions, transcript
    var id: String { rawValue }
}

enum MeetingDateMatch: Equatable, Sendable {
    case recorded(Date)
    case due(Date)
}

struct MeetingSearchHit: Identifiable, Equatable, Sendable {
    let id: String
    let meeting: MeetingListItem
    let kind: MeetingSearchKind
    let title: String
    let detail: String
    let turnIDs: [String]
    let entry: SummaryEntry?
    let ownerName: String?
    /// For ordering only. Present the literal entry.due and confirm any calendar date separately.
    let dueDate: Date?
    let source: ReviewRecord.SourceRevision
    var dateMatch: MeetingDateMatch? = nil

    var duePrecision: MeetingDue.Precision {
        guard kind == .actions, let entry else { return .unknown }
        return MeetingDue.precision(for:entry,anchor:meeting.date,timeZone:meeting.timeZone)
    }

    var dateMatchLabel: String? {
        guard let dateMatch, let zone = TimeZone(identifier:meeting.timeZone) else { return nil }
        var style = Date.FormatStyle().locale(Locale(identifier:"en_IN")).day().month(.abbreviated)
        style.timeZone = zone
        switch dateMatch {
        case .recorded(let date): return "Recorded " + date.formatted(style)
        case .due(let date): return "Due " + date.formatted(style)
        }
    }
}

struct MeetingActionGroup: Identifiable, Equatable, Sendable {
    var id: UUID { meeting.id }
    let meeting: MeetingListItem
    let actions: [MeetingSearchHit]
    var nearestDue: Date? { actions.first?.dueDate }
}

/// Relative days belong to the saved meeting's calendar, never the current
/// user's zone or today's clock. A date-only key denotes a day, not midnight.
enum MeetingDue {
    enum Precision: Equatable, Sendable {
        case unknown
        case day(Date)
        case clock(Date)

        var date: Date? {
            switch self {
            case .unknown: return nil
            case .day(let value), .clock(let value): return value
            }
        }
    }

    fileprivate static let weekdays: [[String]] = [
        ["sunday","ravivar","raviwar","ravivaar","raviwaar","रविवार"],
        ["monday","somvar","somwar","somvaar","somwaar","सोमवार"],
        ["tuesday","mangalvar","mangalwar","mangalvaar","mangalwaar","मंगलवार"],
        ["wednesday","budhvar","budhwar","budhvaar","budhwaar","बुधवार"],
        ["thursday","guruvar","guruwar","guruvaar","guruwaar","गुरुवार"],
        ["friday","shukravar","shukrawar","shukravaar","shukrawaar","शुक्रवार"],
        ["saturday","shanivar","shaniwar","shanivaar","shaniwaar","शनिवार"]
    ]

    static func date(for entry: SummaryEntry, anchor: Date, timeZone: String) -> Date? {
        precision(for:entry,anchor:anchor,timeZone:timeZone).date
    }

    static func precision(for entry: SummaryEntry, anchor: Date, timeZone: String) -> Precision {
        guard !entry.review, entry.dateNeedsReview != true, let due = entry.due,
              let zone = TimeZone(identifier:timeZone) else { return .unknown }
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = zone
        let parts = due.lowercased().split(whereSeparator:\.isWhitespace).map(String.init)
        guard let word = parts.first else { return .unknown }
        let base = cal.startOfDay(for:anchor)
        let day: Date
        if ["today","aaj","आज","tonight"].contains(word) {
            day = base
        } else if word == "tomorrow" {
            guard let tomorrow = cal.date(byAdding:.day,value:1,to:base) else { return .unknown }
            day = tomorrow
        } else if let weekday = weekdays.firstIndex(where:{ $0.contains(word) }) {
            let distance = (weekday + 1 - cal.component(.weekday,from:base) + 7) % 7
            guard let result = cal.date(byAdding:.day,value:distance,to:base) else { return .unknown }
            day = result
        } else {
            let iso = word.split(separator:"-",omittingEmptySubsequences:false)
            guard iso.count == 3, iso[0].count == 4, iso[1].count == 2, iso[2].count == 2,
                  iso.allSatisfy({ $0.allSatisfy(\.isNumber) }),
                  let year = Int(iso[0]), year > 0, let month = Int(iso[1]), let date = Int(iso[2]),
                  let result = cal.date(from:DateComponents(year:year,month:month,day:date)),
                  cal.component(.year,from:result) == year, cal.component(.month,from:result) == month,
                  cal.component(.day,from:result) == date else { return .unknown }
            day = result
        }
        var clockWords = parts.dropFirst()
        if let first = clockWords.first, ["at","by","ko","को"].contains(first) {
            clockWords = clockWords.dropFirst()
        }
        guard !clockWords.isEmpty else { return .day(day) }
        // Never turn separate numbers into a single time. Only a meridiem
        // or an explicit o'clock suffix may be joined to an hour.
        let suffixes = ["am","pm","a.m.","p.m.","a.m","p.m","o’clock","o'clock"]
        guard clockWords.count == 1 || (clockWords.count == 2 && suffixes.contains(clockWords.last ?? "")) else {
            return .unknown
        }
        var time = clockWords.joined()
        if time.hasSuffix(".") { time.removeLast() }
        time = time.replacingOccurrences(of:"a.m",with:"am").replacingOccurrences(of:"p.m",with:"pm")
        if ["morning","afternoon","evening","night"].contains(time) { return .day(day) }
        let meridiem = time.hasSuffix("am") || time.hasSuffix("pm")
        // Preserve a day-only sort key for “at ten”. Only explicit AM/PM
        // may turn that wording into a specific clock time.
        let numberWords = ["one","two","three","four","five","six","seven","eight","nine","ten","eleven","twelve"]
        let wordHour = meridiem ? String(time.dropLast(2)) : time
        if let index = numberWords.firstIndex(of:wordHour) {
            guard meridiem else { return .day(day) }
            time = String(index+1) + String(time.suffix(2))
        } else if numberWords.contains(where: { wordHour == $0 + "o’clock" || wordHour == $0 + "o'clock" }) {
            return .day(day)
        }
        let digits = (meridiem ? String(time.dropLast(2)) : time).split(separator:":",omittingEmptySubsequences:false)
        var hour = 0, minute = 0
        if time == "noon" { hour = 12 }
        else if time != "midnight" {
            guard digits.count == 1 || digits.count == 2,
                  digits.allSatisfy({ (1...2).contains($0.count) && $0.allSatisfy(\.isNumber) }),
                  let value = Int(digits[0]), (0...23).contains(value) else { return .unknown }
            if digits.count == 2 {
                guard digits[1].count == 2, let m = Int(digits[1]), (0...59).contains(m) else { return .unknown }
                minute = m
            } else if !meridiem {
                return (1...12).contains(value) ? .day(day) : .unknown
            }
            // A bare 1–12 hour leaves AM/PM open. A leading zero
            // or a value outside that range indicates 24-hour notation.
            if !meridiem && (1...12).contains(value) && !digits[0].hasPrefix("0") { return .day(day) }
            if meridiem {
                guard (1...12).contains(value) else { return .unknown }
                hour = value % 12 + (time.hasSuffix("pm") ? 12 : 0)
            } else { hour = value }
        }
        // Match strictly within the named day. Neither side of a repeated
        // clock nor a nonexistent DST hour can establish one precise instant.
        guard let result = cal.date(bySettingHour:hour,minute:minute,second:0,of:day,
                                    matchingPolicy:.strict,repeatedTimePolicy:.first),
              cal.isDate(result,inSameDayAs:day),
              result == cal.date(bySettingHour:hour,minute:minute,second:0,of:day,
                                 matchingPolicy:.strict,repeatedTimePolicy:.last)
        else { return .unknown }
        return .clock(result)
    }
}

extension MeetingActionGroup {
    static func precedes(_ left: Self, _ right: Self) -> Bool {
        if left.nearestDue != right.nearestDue {
            return (left.nearestDue ?? .distantFuture) < (right.nearestDue ?? .distantFuture)
        }
        if left.meeting.date != right.meeting.date { return left.meeting.date > right.meeting.date }
        return left.id.uuidString < right.id.uuidString
    }
}

/// One in-memory index per current saved meeting. No search text, voice keys,
/// draft captions or second copy of the history is written to a separate store.
struct MeetingSearchIndex {
    struct Document {
        let hit: MeetingSearchHit
        let title: String
        let body: String

        func score(_ phrase: String, terms: [String]) -> Int? {
            guard !phrase.isEmpty else { return 0 }
            if title == phrase { return 6 }
            if title.hasPrefix(phrase) { return 5 }
            if title.contains(phrase) { return 4 }
            if terms.allSatisfy({ title.contains($0) }) { return 3 }
            if body.contains(phrase) { return 2 }
            return terms.allSatisfy({ body.contains($0) }) ? 1 : nil
        }
    }
    let meeting: MeetingListItem
    let documents: [Document]
    let group: MeetingActionGroup?

    func contains(_ previous: MeetingSearchHit) -> Bool {
        documents.contains { doc in
            let current = doc.hit
            return current.id == previous.id && current.source == previous.source &&
                current.turnIDs == previous.turnIDs && current.title == previous.title &&
                current.entry == previous.entry && current.ownerName == previous.ownerName
        }
    }

    static func normalize(_ input: String) -> String {
        var folded = input.folding(options:[.caseInsensitive,.diacriticInsensitive,.widthInsensitive],
                                   locale:Locale(identifier:"en_US_POSIX"))
        // Treat Indian and western comma groupings alike in amount searches.
        if folded.contains(",") {
            folded = folded.replacingOccurrences(of:#"(?<=\d),(?=\d{2,3}\b)"#,with:"",options:.regularExpression)
        }
        return folded.split { !$0.isLetter && !$0.isNumber }.joined(separator:" ")
    }

    init(_ record: ReviewRecord) {
        let item = record.item
        self.meeting = item
        let view = record.view, lines = view.lines
        var docs = [Document](), tasks = [MeetingSearchHit]()
        let ids = record.speakerIDs
        let labels = Dictionary(uniqueKeysWithValues:ids.enumerated().map {
            ($0.element,view.names[$0.element] ?? "Speaker \($0.offset+1)")
        })
        func add(_ kind: MeetingSearchKind, key: String, title: String, detail: String, turnIDs: [String],
                 entry: SummaryEntry? = nil, owner: String? = nil, date: Date? = nil) {
            let hit = MeetingSearchHit(id:"\(item.id.uuidString)/\(kind.rawValue)/\(key)",meeting:item,kind:kind,
                title:title,detail:detail,turnIDs:turnIDs,entry:entry,ownerName:owner,dueDate:date,source:record.sourceRevision)
            let titleKey = Self.normalize(title)
            // A name merely spoken in a transcript or its title is never
            // indexed as a participant or linked to a different person's voice.
            let body = kind == .people ? titleKey : titleKey+" "+Self.normalize(detail)
            docs.append(Document(hit:hit,title:titleKey,body:body))
            if kind == .actions { tasks.append(hit) }
        }
        add(.meetings,key:"meeting",title:item.title,detail:item.preview,turnIDs:[])
        var participating = [String:[String]]()
        for line in lines where !line.voiceUnclear {
            participating[line.person,default:[]].append(line.id)
        }
        for (i,id) in ids.enumerated() {
            guard let name = labels[id], let sources = participating[id] else { continue }
            add(.people,key:"speaker-\(i)",title:name,detail:item.title,turnIDs:sources)
        }
        if let summary = record.validated {
            if let overview = summary.plainOverview {
                add(.notes,key:"summary",title:overview,detail:"Summary",turnIDs:record.overviewSources)
            }
            for (i,entry) in summary.items.enumerated() {
                let sources = record.summarySources[i]
                let clear = !entry.review && entry.dateNeedsReview != true && entry.evidence.allSatisfy {
                    let row = lines[$0-1]
                    return !row.voiceUnclear && !row.uncertainWords &&
                        (row.reviewReason?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ?? true)
                }
                let assignee = entry.namedOwner ?? entry.owner.flatMap { participating[$0] == nil ? nil : labels[$0] }
                if clear, entry.category == "task", let owner = assignee, !owner.isEmpty {
                    let wording = [owner,entry.due ?? "No date"].joined(separator:" · ")
                    let due = MeetingDue.date(for:entry,anchor:item.date,timeZone:item.timeZone)
                    add(.actions,key:"task-\(i)",title:entry.text,detail:wording,turnIDs:sources,
                        entry:entry,owner:owner,date:due)
                    if entry.namedOwner != nil {
                        add(.people,key:"assigned-\(i)",title:owner,detail:"Assigned task · "+entry.text,turnIDs:sources)
                    }
                } else {
                    add(.notes,key:"note-\(i)",title:entry.text,
                        detail:clear ? entry.category.capitalized : "Needs review",turnIDs:sources,entry:entry)
                }
            }
        }
        for row in lines where !row.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
            let person = row.voiceUnclear ? nil : labels[row.person]
            let missing = ReviewLine.identity(row.person) == nil ? "Unidentified" : "Speaker unconfirmed"
            let description = (person ?? missing) + (row.uncertainWords ? " · Check wording" : "")
            add(.transcript,key:row.id,title:row.text,detail:description,turnIDs:[row.id])
        }
        self.documents = docs
        let sorted = tasks.enumerated().sorted {
            let a = $0.element.dueDate, b = $1.element.dueDate
            if a == b { return $0.offset < $1.offset }
            return (a ?? .distantFuture) < (b ?? .distantFuture)
        }.map(\.element)
        self.group = sorted.isEmpty ? nil : MeetingActionGroup(meeting:item,actions:sorted)
    }
}

/// A date query adds matches without altering the literal full-text search.
/// Resolve each day in the source meeting's time zone, including DST boundaries.
enum MeetingDateQuery {
    case relative(Int)
    case weekday(Int, strict: Bool)
    case date(year: Int?, month: Int, day: Int)

    private static let months = ["january","february","march","april","may","june","july","august",
                                 "september","october","november","december"]

    init?(_ query: String) {
        let parts = query.lowercased().split(whereSeparator:\.isWhitespace).map(String.init)
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        if parts.count == 1 {
            switch parts[0] {
            case "today", "aaj", "आज": self = .relative(0); return
            case "yesterday": self = .relative(-1); return
            case "tomorrow": self = .relative(1); return
            default: break
            }
            let iso = parts[0].split(separator:"-",omittingEmptySubsequences:false)
            if iso.count == 3, iso[0].count == 4, iso[1].count == 2, iso[2].count == 2,
               iso.allSatisfy({ $0.allSatisfy(\.isNumber) }),
               let y = Int(iso[0]), y > 0, let m = Int(iso[1]), let d = Int(iso[2]) {
                self = .date(year:y,month:m,day:d)
                return
            }
        }
        let strict = parts.count == 2 && parts[0] == "last"
        if parts.count == 1 || strict {
            let name = parts[parts.count-1]
            guard let i = MeetingDue.weekdays.firstIndex(where:{
                $0.contains(name) || $0.first.map { String($0.prefix(3)) == name } == true
            }) else { return nil }
            self = .weekday(i+1,strict:strict)
            return
        }
        // Numeric slashed dates have incompatible regional interpretations.
        // Require a written month for dates without an ISO year-month-day.
        let words = parts.map { $0.trimmingCharacters(in:CharacterSet(charactersIn:".,")) }
        let monthIndex = Int(words[0]) == nil ? 0 : 1
        let month = words[monthIndex] == "sept" ? "sep" : words[monthIndex]
        let spelling = words[1-monthIndex]
        guard let m = Self.months.firstIndex(where:{ $0 == month || String($0.prefix(3)) == month }),
              spelling.count <= 2, spelling.allSatisfy(\.isNumber), let day = Int(spelling) else { return nil }
        var year: Int?
        if parts.count == 3 {
            guard words[2].count == 4, words[2].allSatisfy(\.isNumber), let y = Int(words[2]), y > 0 else { return nil }
            year = y
        }
        self = .date(year:year,month:m+1,day:day)
    }

    func interval(reference: Date, timeZone: String) -> DateInterval? {
        guard let zone = TimeZone(identifier:timeZone) else { return nil }
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = zone
        let today = cal.startOfDay(for:reference)
        let target: Date?
        switch self {
        case .relative(let shift):
            target = cal.date(byAdding:.day,value:shift,to:today)
        case .weekday(let weekday,let strict):
            let delta = (cal.component(.weekday,from:today) - weekday + 7) % 7
            target = cal.date(byAdding:.day,value:strict && delta == 0 ? -7 : -delta,to:today)
        case .date(let year,let month,let day):
            guard (1...12).contains(month), (1...31).contains(day) else { return nil }
            let end = year ?? cal.component(.year,from:today)
            var result: Date?
            // A missing year means the most recent occurrence. An eight-year
            // bound also handles February 29 across a non-leap century.
            for y in stride(from:end,through:year ?? end-8,by:-1) {
                guard let date = cal.date(from:DateComponents(year:y,month:month,day:day)),
                      cal.component(.year,from:date) == y, cal.component(.month,from:date) == month,
                      cal.component(.day,from:date) == day, year != nil || date <= today else { continue }
                result = date
                break
            }
            target = result
        }
        return target.flatMap { cal.dateInterval(of:.day,for:$0) }
    }
}

extension MeetingSearchHit {
    func match(in day: DateInterval) -> MeetingDateMatch? {
        switch kind {
        case .meetings where meeting.date >= day.start && meeting.date < day.end:
            return .recorded(meeting.date)
        case .actions:
            guard let dueDate, dueDate >= day.start, dueDate < day.end else { return nil }
            return .due(dueDate)
        default: return nil
        }
    }
}
