import Foundation
import CryptoKit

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
    // Optional for earlier files. A caption disagreement alone need not
    // invalidate an otherwise clear meeting topic.
    var decoderWarning: Bool?
    var reviewReason: String?

    init(id: String, start: Double?, end: Double?, text: String, person: String?,
         sourceSpeakerID: String? = nil, firstPass: String? = nil, overlap: Bool = false,
         uncertainWords: Bool = false, reviewReason: String? = nil, wordIDs: [String] = [],
         decoderWarning: Bool = false) {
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
        self.decoderWarning = decoderWarning ? true : nil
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
            let unclear = row.voiceUnclear
            return LocalBrief.Turn(id:i+1, speaker:(unclear || row.uncertainWords) ? nil : row.person,
                                   text:row.text, uncertainSpeaker:unclear, uncertainWords:row.uncertainWords)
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

    // A user-confirmed alias of the same voice keeps task completion and
    // destination receipts. Reassigning a turn to a different person must
    // still create an independent state. This only lives in the projection.
    struct CombinedOwner: Equatable, Sendable {
        var source: String
        var target: String
    }
    var combinedOwners: [Int:CombinedOwner] = [:]
    // Projection only. Neither the stored transcript nor the evidence on the
    // current action is rewritten to retrieve an older status.
    struct RepeatedClock: Equatable, Sendable {
        let current: SummaryEntry
        let second: SummaryEntry
    }
    var repeatedClocks: [Int:RepeatedClock] = [:]
    func receiptOwner(_ note: SummaryEntry) -> String? {
        guard let owner = note.owner, !combinedOwners.isEmpty else { return note.owner }
        var prior: String?
        for row in note.evidence {
            guard let link = combinedOwners[row], link.target == owner else { continue }
            if let prior, prior != link.source { return owner }
            prior = link.source
        }
        return prior ?? owner
    }
}

/// A revision identifies the exact accepted source and its aliases. Undo removes
/// the most recent overlay, then advances the clock so stale generation cannot win.
struct ReviewRecord: Codable, Sendable, Equatable {
    /// Authored by the owner of this device. These never represent a promise
    /// attributed to a speaker and do not participate in notes regeneration.
    struct PersonalTask: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let title: String
        let turnIDs: [String]
        let due: Date?
        let includeTime: Bool

        static func cleanTitle(_ input: String) -> String? {
            let value = input.split(whereSeparator:\.isWhitespace).joined(separator:" ")
            guard !value.isEmpty, value.utf8.count <= 512, value.count <= 120,
                  !value.unicodeScalars.contains(where:CharacterSet.controlCharacters.contains) else { return nil }
            return value
        }

        // Store absolute dates. Only the display projection passes an explicit
        // calendar day to the existing editor. Never infer "tomorrow" relative
        // to a recording made on a different day.
        func dueText(in zone: String) -> String? {
            guard let due, let timeZone = TimeZone(identifier:zone) else { return nil }
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = timeZone
            let c = calendar.dateComponents([.year,.month,.day,.hour,.minute],from:due)
            guard let y = c.year, (1...9999).contains(y), let m = c.month, let d = c.day else { return nil }
            let day = String(format:"%04d-%02d-%02d",y,m,d)
            guard includeTime, let hour = c.hour, let minute = c.minute else { return day }
            return day + String(format:" %d:%02d", (hour+11)%12+1, minute) + (hour < 12 ? " am" : " pm")
        }
    }

    enum Change: Codable, Sendable, Equatable {
        case alias(String, String)
        case title(String)  // An empty string restores the automatic title.
        case turnVoice(String, String)
        // A single reversible meeting edit. Only turns confidently assigned
        // at this point in the revision history move to the selected voice.
        case combineVoice(from: String, into: String)
        case turnText(String, String)
        // User checked the final wording of these exact turns together.
        // This never assigns a voice or resolves a separate missing-speech dispute.
        case verifyWording([String])
        case confirmReview(String)
        // Older records used immutable row positions. Continue reading those overlays.
        case speaker(Int, String)
        case wording(Int, String)

        var displayOnly: Bool {
            switch self {
            case .alias, .title: true
            default: false
            }
        }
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
    var localNotesVersion: Int?
    static let extractionVersion = 9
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
    /// Display-only, scoped to this record. Raw speaker IDs remain the evidence.
    var suggestedNames: [String:String]?
    var nameOrigins: [String:String]?
    var personalTasks: [PersonalTask]?

    var customTitle: String? {
        for change in changes.reversed() {
            guard case let .title(value) = change else { continue }
            let text = value.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= 100, text.unicodeScalars.count <= 256,
                  text.rangeOfCharacter(from:.controlCharacters) == nil else { return nil }
            return text
        }
        return nil
    }

    var pendingReviews: [SpeechReview] {
        guard let reviewItems, !reviewItems.isEmpty else { return [] }
        guard !changes.isEmpty else { return reviewItems }
        let confirmed = Set(changes.compactMap { change -> String? in
            if case .confirmReview(let id) = change { return id }
            return nil
        })
        return reviewItems.filter { !confirmed.contains($0.id) }
    }

    var sourceRevision: SourceRevision {
        SourceRevision(meeting:id, input:inputRevision, revision:revision)
    }

    var speakerIDs: [String] {
        var seen = Set<String>()
        // Pre-handoff diagnostic records carried only a fixed expected count.
        // New hosts always save an explicit array, including an empty one.
        let legacy = expected == 3 ? ["A","B","C"] : (expected == 2 ? ["A","B"] : [])
        var identifiers = [String]()
        func include(_ key:String) {
            if seen.insert(key).inserted, let identity = ReviewLine.identity(key) { identifiers.append(identity) }
        }
        for row in original { include(row.person) }
        for key in knownSpeakerIDs ?? legacy { include(key) }
        return identifiers
    }

    mutating func discardCurrentNotes() {
        summary = nil
        summarySources = []
        overviewSources = []
        summaryRevision = nil
        notesSource = nil
        notesEngine = nil
    }

    typealias ResolvedView = (lines:[ReviewLine], names:[String:String], edited:Set<Int>, merged:[Int:String])

    /// A single read of the current overlays and evidence for one display or
    /// index pass. Never cached between revisions or serialized with a record.
    struct Snapshot: Sendable {
        private let record: ReviewRecord
        let pendingReviews: [SpeechReview]
        let view: ResolvedView
        let validated: MeetingSummary?
        private let blocked: Set<Int>
        var speakerIDs: [String] { record.speakerIDs }

        fileprivate init(_ record:ReviewRecord) {
            self.record = record
            let pending = record.pendingReviews
            self.pendingReviews = pending
            let resolved = record.makeView(pending:pending)
            self.view = resolved
            let notes = record.linkedSummary.map { record.redacted($0,lines:resolved.lines) }
            self.validated = notes
            self.blocked = Set((notes?.items ?? []).filter { $0.review || $0.dateNeedsReview == true }
                .flatMap(\.evidence))
        }

        /// Keep the library, search, Ask Buddy and paired agents grounded in the same
        /// reviewed transcript as the meeting page. Never synthesize across gaps.
        var overviewPassages: [LocalBrief.DigestPassage] {
            guard !record.isPartial, record.gaps.isEmpty else { return [] }
            let lines = view.lines
            return LocalBrief.sourceDigest(ReviewLine.turns(lines),items:validated?.items ?? []).filter { passage in
                !passage.ids.isEmpty && passage.ids.allSatisfy { n in
                    n > 0 && n <= lines.count && n <= record.original.count && lines[n-1].id == record.original[n-1].id
                }
            }
        }
        /// A short subject line should never displace a useful conclusion.
        /// Keep up to two clear, independently cited details. Let the other
        /// sections present decisions, actions and questions just once.
        var displayPassages: [LocalBrief.DigestPassage]? {
            guard let notes = validated else { return nil }
            if notes.citedRows == [] { return overviewPassages }
            guard notes.isTopicLead, let text = notes.plainOverview else { return nil }
            let lead = MeetingSearchIndex.normalize(text)
            let others = notes.items.filter { !$0.review }.map { (Set($0.evidence), MeetingSearchIndex.normalize($0.text)) }
            let count = notes.items.contains { $0.category == "decision" && !$0.review } ? 1 : 2
            var result = [LocalBrief.DigestPassage]()
            for point in overviewPassages where clearEvidence(point.ids) {
                let key = MeetingSearchIndex.normalize(point.text)
                guard !key.isEmpty, key.count >= 12, !lead.contains(key),
                      !others.contains(where: { sources, line in
                          !sources.isDisjoint(with:point.ids) && !line.isEmpty &&
                              (line.contains(key) || key.contains(line))
                      }) else { continue }
                result.append(point)
                if result.count == count { break }
            }
            return result
        }

        func clearEvidence(_ ids:[Int]) -> Bool {
            let rows = view.lines
            return !ids.isEmpty && blocked.isDisjoint(with:ids) && ids.allSatisfy { n in
                guard n > 0, n <= rows.count else { return false }
                let line = rows[n-1]
                return !line.uncertainWords && !line.voiceUnclear && !line.overlap &&
                    (line.reviewReason?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ?? true)
            }
        }

        fileprivate func item(passages:[LocalBrief.DigestPassage]? = nil, titleHint:String? = nil,
                              updating:Bool = false) -> MeetingListItem {
            let isPartial = record.isPartial, date = record.date, timeZone = record.timeZone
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
            let citations = notes?.citedRows ?? []
            let usable = !isPartial && isClear(citations) && blocked.isDisjoint(with:citations)
            let overview = usable ? notes?.plainOverview : nil
            // A disputed attribution can still have a recognizable subject.
            // Only the topic is extracted. The preview keeps its stricter gate.
            let title = record.customTitle ?? titleHint ?? MeetingTopic.title(overview:notes?.plainOverview, decision:decision?.text, task:tasks.first?.text,
                rows:rows, blocked:blocked, date:date, timeZone:timeZone)
            let preview: String
            if notes?.isTopicLead == true, let outcome = decision?.text, !outcome.isEmpty && outcome != title {
                preview = outcome
            } else if let overview, !overview.isEmpty && overview != title {
                preview = overview
            } else if let outcome = decision?.text, !outcome.isEmpty && outcome != title {
                preview = outcome
            } else if let next = tasks.first(where: { $0.text != title }) {
                preview = next.text
            } else if citations.isEmpty, notes != nil,
                      let excerpt = (passages ?? overviewPassages).first(where: { clearEvidence($0.ids) && $0.text != title }) {
                preview = excerpt.text
            } else if !blocked.isEmpty {
                preview = "Needs review"
            } else if notes == nil {
                preview = updating ? "Updating notes…" : "Open transcript"
            } else {
                preview = ""
            }
            var identities = [Int:MeetingListItem.CombinedOwner]()
            if !view.merged.isEmpty {
                for task in tasks {
                    guard let owner = task.owner else { continue }
                    for id in task.evidence where rows[id-1].person == owner {
                        identities[id] = .init(source:view.merged[id] ?? owner, target:owner)
                    }
                }
            }
            var pairs = [Int:MeetingListItem.RepeatedClock]()
            for task in tasks where task.evidence.count == 2 {
                let first = task.evidence[0], last = task.evidence[1]
                guard last == first + 1, let owner = task.owner, task.namedOwner == nil,
                      rows[first-1].text == task.text,
                      (view.merged[first] ?? owner) == (view.merged[last] ?? owner),
                      task.evidence.allSatisfy({ id in
                          let old = record.original[id-1]
                          return rows[id-1].person == owner && rows[id-1].text == old.text &&
                              (view.merged[id] ?? owner) == old.person
                      }),
                      let due = LocalBrief.repeatedClock(task,restatement:rows[last-1].text) else { continue }
                var second = task
                second.text = rows[last-1].text
                second.due = due
                second.evidence = [last]
                let time = MeetingDue.precision(for:task,anchor:date,timeZone:timeZone)
                guard case .clock = time, MeetingDue.precision(for:second,anchor:date,timeZone:timeZone) == time
                else { continue }
                pairs[first] = .init(current:task,second:second)
            }
            return MeetingListItem(id:record.id, date:date, duration:record.duration,
                title:String(title.prefix(100)), isPartial:isPartial,
                preview:String(preview.prefix(220)), timeZone:timeZone,
                speakerCount:Set(rows.filter { !$0.voiceUnclear }.map(\.person)).count, combinedOwners:identities,
                repeatedClocks:pairs)
        }
    }

    var snapshot: Snapshot { Snapshot(self) }
    var item: MeetingListItem { snapshot.item() }
    var overviewPassages: [LocalBrief.DigestPassage] {
        guard !isPartial, gaps.isEmpty else { return [] }
        return snapshot.overviewPassages
    }
    func clearEvidence(_ ids:[Int]) -> Bool { snapshot.clearEvidence(ids) }

    var view: ResolvedView { makeView(pending:pendingReviews) }

    private func makeView(pending:[SpeechReview]) -> ResolvedView {
        var names = suggestedNames ?? [:]
        guard !changes.isEmpty else {
            return (SpeechReview.flagged(original,pending:pending),names,[],[:])
        }
        var rows = original
        var touched = Set<Int>()
        var merged = [Int:String]()
        let needsLocations = changes.contains {
            switch $0 {
            case .turnVoice, .turnText, .verifyWording: true
            default: false
            }
        }
        let locations = needsLocations
            ? Dictionary(rows.enumerated().lazy.map { ($0.element.id,$0.offset) },uniquingKeysWith:{ first,_ in first })
            : [:]
        func assign(_ i: Int?, _ value: String) {
            guard let i, rows.indices.contains(i) else { return }
            touched.insert(i)
            merged[i+1] = nil
            rows[i].person = value
            rows[i].firstPass = nil
            rows[i].speakerConfirmed = value != "?"
            if !rows[i].uncertainWords {
                rows[i].reviewReason = value == "?" ? "Speaker unconfirmed" : nil
            }
        }
        func wording(_ i: Int?, _ text: String) {
            guard let i, rows.indices.contains(i) else { return }
            touched.insert(i)
            rows[i].text = text
            rows[i].uncertainWords = false
            rows[i].decoderWarning = nil
            rows[i].reviewReason = rows[i].voiceUnclear ? "Speaker unconfirmed" : nil
        }
        for change in changes {
            switch change {
            case .title: break
            case let .alias(id,value): names[id] = value.isEmpty ? nil : value
            case let .turnVoice(id,value): assign(locations[id],value)
            case let .combineVoice(from,into):
                guard from != into, ReviewLine.identity(from) != nil, ReviewLine.identity(into) != nil,
                      rows.contains(where: { $0.person == into && !$0.voiceUnclear }) else { continue }
                for i in rows.indices where rows[i].person == from && !rows[i].voiceUnclear {
                    // Keep original speaker ID, uncertainty, words, timing
                    // and profile eligibility independent of the new label.
                    touched.insert(i)
                    if merged[i+1] == nil { merged[i+1] = from }
                    rows[i].person = into
                    rows[i].speakerConfirmed = true
                }
            case let .turnText(id,text): wording(locations[id],text)
            case let .verifyWording(ids):
                for id in ids {
                    if let index = locations[id] {
                        let current = rows[index].text
                        wording(index,current)
                    }
                }
            case .confirmReview: break
            case let .speaker(i,value): assign(i,value)
            case let .wording(i,text): wording(i,text)
            }
        }
        // Restoring the original text or voice clears the edit marker.
        // Speech disputes are applied afterwards, as before.
        let edited = Set(touched.compactMap { rows[$0] == original[$0] ? nil : $0+1 })
        return (SpeechReview.flagged(rows,pending:pending),names,edited,merged)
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
        guard let linkedSummary else { return nil }
        return redacted(linkedSummary,lines:view.lines)
    }

    private func redacted(_ linked:MeetingSummary, lines:[ReviewLine]) -> MeetingSummary {
        // linkedSummary already checked every evidence index and stable turn
        // ID. The overlay never changes row order or length.
        var result = linked
        for i in result.items.indices where result.items[i].evidence.contains(where:{ lines[$0-1].uncertainWords }) {
            result.items[i].review = true
            result.items[i].owner = nil
            result.items[i].namedOwner = nil
            if result.items[i].due != nil { result.items[i].dateNeedsReview = true }
            result.items[i].due = nil
            if result.items[i].category == "decision" { result.items[i].category = "review" }
        }
        return result
    }

    /// Rebuild only from this revision's final transcript. Never reuse a previous
    /// revision's task, owner or date, or infer commitments across a gap.
    @discardableResult
    mutating func prepareLocalNotes() -> Bool { prepareLocalBrief() != nil }

    mutating func prepareLocalBrief() -> LocalBrief.Prepared? {
        guard !isPartial, gaps.isEmpty, !original.isEmpty,
              let prepared = LocalBrief.Prepared(ReviewLine.turns(view.lines)) else { return nil }
        let result = prepared.summary
        guard result.citedRows == [],
              result.items.allSatisfy({ !$0.evidence.isEmpty &&
                  Set($0.evidence).count == $0.evidence.count &&
                  $0.evidence.allSatisfy { original.indices.contains($0-1) } })
        else { return nil }
        summary = result
        summaryRevision = revision
        notesSource = sourceRevision
        overviewSources = []
        let stableIDs = original.map(\.id)
        summarySources = result.items.map { entry in entry.evidence.map { stableIDs[$0-1] } }
        notesState = "Key points and actions from the transcript"
        notesEngine = "On-device transcript"
        localNotesVersion = Self.extractionVersion
        return prepared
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
        // The baseline was just checked against the exact same turns. A
        // display alias cannot change words, voice IDs or outstanding flags.
        let current = linkedSummary
        if let originalNotes, current == originalNotes, changes.allSatisfy(\.displayOnly) { return }
        guard let linked = current,
              let reviewed = LocalBrief.validated(linked, against:ReviewLine.turns(view.lines)) else {
            discardCurrentNotes()
            notesState = "Notes unavailable. Retry on this device."
            return
        }
        summary = reviewed
    }

}

/// Optional positions into the already validated original. Recreate only
/// literal excerpts, never an inferred phrase or combined sentence. If even
/// one excerpt can't be reproduced, use the full ranking algorithm instead.
private struct HistorySelections: Codable, Equatable, Sendable {
    struct Span: Codable, Equatable {
        let row: Int
        let start: Int
        let count: Int
        let index: Int
        let uppercase: Bool

        init?(_ value:String, row:Int, source:String, index:Int = 0) {
            guard !value.isEmpty, let span = source.range(of:value,options:.caseInsensitive) else { return nil }
            let original = String(source[span])
            self.row = row
            self.index = index
            start = source.utf8.distance(from:source.startIndex,to:span.lowerBound)
            count = original.utf8.count
            uppercase = !original.utf8.elementsEqual(value.utf8)
            guard string(in:source)?.utf8.elementsEqual(value.utf8) == true else { return nil }
        }

        func string(in source:String) -> String? {
            let bytes = source.utf8
            guard start >= 0, count > 0, start <= bytes.count, count <= bytes.count - start else { return nil }
            let lower = bytes.index(bytes.startIndex, offsetBy:start)
            let upper = bytes.index(lower, offsetBy:count)
            guard let text = String(bytes:bytes[lower..<upper],encoding:.utf8) else { return nil }
            return uppercase ? text.prefix(1).uppercased() + text.dropFirst() : text
        }
    }

    var title: Span?
    var excerpts: [Span]?

    init() {}
    init(_ index:MeetingSearchIndex, record:ReviewRecord) {
        guard record.changes.isEmpty else { return }
        for (i, line) in record.original.prefix(100).enumerated() {
            if let span = Span(index.meeting.title,row:i,source:line.text) { title = span; break }
        }
        guard let passages = index.overviewPassages else { return }
        var positions = [Span]()
        for passage in passages {
            guard passage.ids.count == 1, let row = passage.ids.first, row > 0, row <= record.original.count,
                  let span = Span(passage.text,row:row-1,source:record.original[row-1].text,index:passage.id)
            else { return }
            positions.append(span)
        }
        excerpts = positions
    }

    func load(_ record:ReviewRecord) -> (String?,[LocalBrief.DigestPassage]?) {
        let rows = record.original
        guard record.changes.isEmpty, !record.isPartial, record.gaps.isEmpty else { return (nil,nil) }
        let subject = title.flatMap { rows.indices.contains($0.row) ? $0.string(in:rows[$0.row].text) : nil }
        guard let excerpts, excerpts.count <= 12 else { return (subject,nil) }
        var restored = [LocalBrief.DigestPassage]()
        for span in excerpts {
            guard rows.indices.contains(span.row), span.index >= 0,
                  let text = span.string(in:rows[span.row].text) else { return (subject,nil) }
            restored.append(.init(ids:[span.row+1],text:text,id:span.index))
        }
        return (subject,restored)
    }
}

/// A receipt contains a digest of the exact bytes previously checked with
/// these rules and optional numeric offsets. No meeting text, name or ID goes
/// in the cache. It can disappear at any time. Reads still decode and check
/// the original file, including its IDs, evidence links and review flags.
private struct HistoryChecks {
    private static let maximum = 16_384
    private static let maximumBytes = 4_194_304
    private let file: URL?
    private let scope: Data
    private let previous: [String:HistorySelections]
    private var current = [String:HistorySelections]()

    init(file: URL?, localNotes: Bool) {
        self.file = file
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "development"
        let environment = ProcessInfo.processInfo.operatingSystemVersionString
        let region = "\(Locale.current.identifier)|\(TimeZone.current.identifier)|\(Calendar.current.identifier)"
        scope = Data("history-2|\(build)|\(ReviewRecord.extractionVersion)|\(localNotes)|\(environment)|\(region)|".utf8)
        // URL caches fileSizeKey across atomic replacements. A scan can
        // expand the receipt with excerpts, so check the current file here.
        guard let file, let attributes = try? FileManager.default.attributesOfItem(atPath:file.path),
              let size = attributes[.size] as? NSNumber, size.intValue > 32, size.intValue <= Self.maximumBytes,
              let data = try? Data(contentsOf:file), data.count == size.intValue,
              SHA256.hash(data:data.dropFirst(32)).elementsEqual(data.prefix(32)),
              let loaded = try? JSONDecoder().decode([String:HistorySelections].self,from:data.dropFirst(32)),
              loaded.count <= Self.maximum else { previous = [:]; return }
        previous = loaded
    }

    func fingerprint(_ data: Data) -> String? {
        guard file != nil else { return nil }
        var hash = SHA256()
        hash.update(data:scope)
        hash.update(data:data)
        return Data(hash.finalize()).base64EncodedString()
    }

    mutating func alreadyChecked(_ key: String) -> Bool {
        guard let positions = previous[key] else { return false }
        if current.count < Self.maximum { current[key] = positions }
        return true
    }

    mutating func remember(_ key: String) {
        if current.count < Self.maximum { current[key] = HistorySelections() }
    }

    mutating func index(_ record:ReviewRecord, key:String?) -> MeetingSearchIndex {
        guard let key, current[key] != nil else { return MeetingSearchIndex(record) }
        if let saved = previous[key], saved != HistorySelections() {
            return MeetingSearchIndex(record, positions:saved)
        }
        let index = MeetingSearchIndex(record)
        current[key] = HistorySelections(index,record:record)
        return index
    }

    func finish() {
        guard let file, current != previous else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let content = try? encoder.encode(current), content.count + 32 <= Self.maximumBytes else { return }
        let bytes = current.isEmpty ? Data() : Data(SHA256.hash(data:content)) + content
        #if os(iOS)
        try? bytes.write(to:file,options:[.atomic,.completeFileProtection])
        #else
        try? bytes.write(to:file,options:[.atomic])
        #endif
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
    // Custom stores may use a different notes provider. The phone's store
    // always has transcript-based notes, even while inference is unavailable.
    let localNotes: Bool
    private let validationFile: URL?
    private static var defaultChecks: URL? {
        #if os(iOS) && !targetEnvironment(macCatalyst)
        return URL.cachesDirectory.appending(path:"BuddyHistoryChecks.dat")
        #else
        return nil
        #endif
    }
    init() {
        self.init(directory:URL.applicationSupportDirectory.appending(path:"BuddyMeetings", directoryHint:.isDirectory),
                  localNotes:true,validationFile:Self.defaultChecks)
    }
    init(directory: URL, localNotes: Bool = false, validationFile: URL? = nil) {
        self.validationFile = validationFile
        self.directory = directory
        self.localNotes = localNotes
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
            try canReplace(current,with:record)
        } else if record.storageVersion != nil { throw Conflict.deleted }
        let (next,data) = try encodedUpdate(record)
        let target = file(record.id)
        try write(data,to:target)
        // The atomic write succeeded. Even if setting the backup flag needs
        // another attempt, retry against this version rather than the old one.
        record.storageVersion = next.storageVersion
        try excludeFromBackup(target)
    }

    /// Validating a large saved meeting and encoding all its word IDs can
    /// cost a frame or more. Prepare away from the UI, then atomically apply
    /// only if the exact bytes just checked are still current.
    struct PendingReplacement: Sendable {
        fileprivate let file: URL
        fileprivate let before: Data
        fileprivate let after: Data
        fileprivate let record: ReviewRecord
    }

    func prepareReplacement(_ record:ReviewRecord) throws -> PendingReplacement {
        guard record.storageVersion != nil else { throw Conflict.changed }
        let url = file(record.id)
        let before = try Data(contentsOf:url)
        let current = try decode(record.id,data:before)
        try canReplace(current,with:record)
        try Task.checkCancellation()
        let (next,after) = try encodedUpdate(record)
        return PendingReplacement(file:url,before:before,after:after,record:next)
    }

    func commit(_ replacement:PendingReplacement) throws -> ReviewRecord {
        Self.writer.lock()
        defer { Self.writer.unlock() }
        let url = file(replacement.record.id)
        guard url == replacement.file, try Data(contentsOf:url) == replacement.before else { throw Conflict.changed }
        try write(replacement.after,to:url)
        try excludeFromBackup(url)
        return replacement.record
    }

    private func canReplace(_ prior:ReviewRecord, with record:ReviewRecord) throws {
        guard prior.storageVersion == record.storageVersion, prior.inputRevision == record.inputRevision,
              prior.revision <= record.revision else { throw Conflict.changed }
    }

    private func encodedUpdate(_ record:ReviewRecord) throws -> (ReviewRecord,Data) {
        guard record.summary == nil || record.validated != nil else { throw CocoaError(.fileWriteUnknown) }
        var next = record
        next.storageVersion = UUID()
        return (next,try JSONEncoder().encode(next))
    }

    private func write(_ data:Data,to target:URL) throws {
        #if os(iOS)
        try data.write(to:target,options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:target,options:[.atomic])
        #endif
    }

    private func excludeFromBackup(_ url:URL) throws {
        var target = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try target.setResourceValues(flags)
    }

    private func read(_ id: UUID) throws -> ReviewRecord {
        try decode(id, data:Data(contentsOf:file(id)))
    }
    private func decode(_ id: UUID, data: Data) throws -> ReviewRecord {
        var record = try JSONDecoder().decode(ReviewRecord.self,from:data)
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
    private struct Pending {
        let record: ReviewRecord
        let fingerprint: String?
    }

    private func pending(_ id: UUID, checks: HistoryChecks?) throws -> Pending {
        // Decode the same immutable bytes that the digest refers to, even
        // when another window replaces the file during a library scan.
        let data = try Data(contentsOf:file(id))
        return Pending(record:try decode(id, data:data), fingerprint:checks?.fingerprint(data))
    }

    private func resolve(_ entry: Pending, checks: inout HistoryChecks) -> ReviewRecord {
        let stored = entry.record
        guard let key = entry.fingerprint else { return checked(stored) }
        var candidate = stored
        // Older local summaries can be identical after a rules upgrade
        // apart from the version number. Only the full equality check below
        // can certify this promotion. Never cache a repair or new summary.
        if localNotes, candidate.notesEngine == "On-device transcript",
           candidate.summary != nil, candidate.summary?.plainOverview == nil,
           !candidate.isPartial, candidate.gaps.isEmpty {
            candidate.localNotesVersion = ReviewRecord.extractionVersion
        }
        if checks.alreadyChecked(key) { return candidate }
        let result = checked(stored)
        if result == candidate { checks.remember(key) }
        return result
    }

    func load(_ id: UUID) throws -> ReviewRecord {
        guard validationFile != nil else { return checked(try read(id)) }
        var checks = HistoryChecks(file:validationFile, localNotes:localNotes)
        let entry = try pending(id, checks:checks)
        return resolve(entry,checks:&checks)
    }

    /// Reuse an earlier scan's verified excerpt positions only for the exact
    /// bytes we just read. A single open must never replace the library cache.
    func loadIndexed(_ id: UUID) throws -> (ReviewRecord,MeetingSearchIndex) {
        try Task.checkCancellation()
        var checks = HistoryChecks(file:validationFile,localNotes:localNotes)
        let entry = try pending(id,checks:checks)
        try Task.checkCancellation()
        let record = resolve(entry,checks:&checks)
        try Task.checkCancellation()
        return (record,checks.index(record,key:entry.fingerprint))
    }

    private func checked(_ stored: ReviewRecord) -> ReviewRecord {
        var record = stored
        // A rules upgrade would otherwise run the same reconciliation for
        // the original notes and the replacement. Regenerate once, checking
        // the entire original result including review flags and evidence.
        // Earlier edits and disputes always take the independent checks.
        if localNotes, stored.notesEngine == "On-device transcript",
           stored.localNotesVersion != ReviewRecord.extractionVersion,
           stored.summary?.citedRows == [], stored.originalNotes == stored.summary,
           stored.changes.isEmpty, stored.reviewItems?.isEmpty != false {
            if record.prepareLocalNotes(), record.summary == stored.originalNotes { return record }
            record = stored
        }
        record.checkStoredNotes()
        // Recompute old excerpt-only and interrupted sessions in memory. A
        // read never writes to disk or invalidates another scene's save token.
        if localNotes, record.summary?.plainOverview == nil,
           record.notesEngine != "On-device transcript" || record.summary == nil ||
           record.localNotesVersion != ReviewRecord.extractionVersion {
            record.prepareLocalNotes()
        }
        return record
    }
    func recent() throws -> (items:[MeetingListItem], unreadable:Int) {
        let result = try records()
        return (result.items.map(\.item), result.unreadable)
    }
    func records() throws -> (items:[ReviewRecord], unreadable:Int) {
        let pending = try readQueue(cancellable:false,checks:nil)
        return (pending.items.reversed().map { checked($0.record) },pending.unreadable)
    }

    /// Read each saved file once. Only the actual meeting date gives the
    /// right order after imports, edits and renames. Unchecked notes never
    /// leave this store, even during a progressive library scan.
    private func readQueue(cancellable:Bool, checks:HistoryChecks?) throws -> (items:[Pending], unreadable:Int) {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at:directory,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile {
            return ([],0)
        }
        var items = [Pending]()
        var errors = 0
        for url in urls {
            if cancellable { try Task.checkCancellation() }
            guard url.pathExtension == "json", let id = UUID(uuidString:url.deletingPathExtension().lastPathComponent) else { continue }
            do { items.append(try pending(id,checks:checks)) }
            catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile {
                // A deletion may race the directory listing.
                continue
            } catch { errors += 1 }
        }
        items.sort { a,b in
            let lhs = a.record, rhs = b.record
            return lhs.date == rhs.date ? lhs.id.uuidString > rhs.id.uuidString : lhs.date < rhs.date
        }
        return (items,errors)
    }

    /// Stream validated revisions newest first and release their raw rows
    /// as each immutable index takes their place. Only successful scans
    /// can replace the disposable receipt set. Meeting files are never edited.
    func scanRecords(_ accept: (ReviewRecord, Bool) async throws -> Void) async throws -> Int {
        try await scan(prepare:{ _,record,_ in record }, accept)
    }

    func scanIndexes(_ accept: (MeetingSearchIndex, Bool) async throws -> Void) async throws -> Int {
        try await scan(prepare:{ checks,record,key in checks.index(record,key:key) }, accept)
    }

    /// A cancelled question should stop reading the library between records.
    /// Read existing validations without publishing a competing cache revision.
    func recordsForQuestion() async throws -> (items:[ReviewRecord], unreadable:Int) {
        try Task.checkCancellation()
        var items = [ReviewRecord]()
        let errors = try await scan(updateCache:false, prepare:{ _,record,_ in record }) { record,_ in
            items.append(record)
        }
        return (items,errors)
    }

    private func scan<Value>(updateCache:Bool = true,
                             prepare: (inout HistoryChecks,ReviewRecord,String?) -> Value,
                             _ accept:(Value,Bool) async throws -> Void) async throws -> Int {
        var checks = HistoryChecks(file:validationFile,localNotes:localNotes)
        var queue = try readQueue(cancellable:true,checks:checks)
        while let next = queue.items.popLast() {
            try Task.checkCancellation()
            let record = resolve(next,checks:&checks)
            try await accept(prepare(&checks,record,next.fingerprint),queue.items.isEmpty)
        }
        try Task.checkCancellation()
        if updateCache && queue.unreadable == 0 { checks.finish() }
        return queue.unreadable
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

    // Resolve once during indexing. The inbox can be refreshed many times
    // as statuses change, and the spoken deadline belongs to this revision.
    let duePrecision: MeetingDue.Precision
    let homeDeadline: Date?

    init(id:String, meeting:MeetingListItem, kind:MeetingSearchKind, title:String, detail:String,
         turnIDs:[String], entry:SummaryEntry?, ownerName:String?, dueDate:Date?,
         source:ReviewRecord.SourceRevision, dateMatch:MeetingDateMatch? = nil) {
        self.id = id
        self.meeting = meeting
        self.kind = kind
        self.title = title
        self.detail = detail
        self.turnIDs = turnIDs
        self.entry = entry
        self.ownerName = ownerName
        self.source = source
        self.dateMatch = dateMatch
        if kind == .actions, let entry {
            duePrecision = MeetingDue.precision(for:entry,anchor:meeting.date,timeZone:meeting.timeZone)
        } else { duePrecision = .unknown }
        self.dueDate = dueDate ?? duePrecision.date
        // Only Up next uses the end of a floating day. An untimed "today"
        // must not displace an imminent clock, or change a calendar export.
        if case .day(let day) = duePrecision, let zone = TimeZone(identifier:meeting.timeZone) {
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = zone
            homeDeadline = calendar.dateInterval(of:.day,for:day)?.end ?? day
        } else { homeDeadline = self.dueDate }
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

    fileprivate static let weekdays = LocalBrief.weekdays

    static func date(for entry: SummaryEntry, anchor: Date, timeZone: String) -> Date? {
        precision(for:entry,anchor:anchor,timeZone:timeZone).date
    }

    static func precision(for entry: SummaryEntry, anchor: Date, timeZone: String) -> Precision {
        guard !entry.review, entry.dateNeedsReview != true, let due = entry.due,
              let zone = TimeZone(identifier:timeZone) else { return .unknown }
        var cal = Calendar(identifier:.gregorian)
        cal.timeZone = zone
        var parts = due.lowercased().split(whereSeparator:\.isWhitespace).map(String.init)
        if parts.starts(with:["day","after","tomorrow"]) {
            parts.replaceSubrange(0..<3,with:["day after tomorrow"])
        } else if parts.count > 1 && ["this","इस"].contains(parts[0]) &&
            weekdays.contains(where: { $0.contains(parts[1]) }) {
            parts.removeFirst()
        }
        guard let word = parts.first else { return .unknown }
        let base = cal.startOfDay(for:anchor)
        let day: Date
        if ["today","aaj","आज","tonight"].contains(word) {
            day = base
        } else if word == "tomorrow" || word == "day after tomorrow" {
            guard let tomorrow = cal.date(byAdding:.day,value:word == "tomorrow" ? 1 : 2,to:base) else { return .unknown }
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
        // A stated part of the day or “पाँच बजे” without AM/PM is
        // useful for sorting, but cannot create a clock appointment.
        if let spoken = LocalBrief.spokenTime(clockWords) {
            guard let suffix = spoken.suffix else { return .day(day) }
            let minutes = spoken.minute.map { String(format:":%02d",$0) } ?? ""
            clockWords = [String(spoken.hour) + minutes + suffix]
        } else if let start = clockWords.first, LocalBrief.spokenPeriods.contains(start) {
            if clockWords.count == 1 { return .day(day) }
            clockWords = clockWords.dropFirst()
        }
        // Never turn separate numbers into a single time. Only a meridiem
        // or an explicit o'clock suffix may be joined to an hour.
        let suffixes = ["am","pm","am.","pm.","a.m.","p.m.","a.m","p.m","o’clock","o'clock"]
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
        guard let result = uniqueMinute(hour:hour,minute:minute,on:day,in:cal) else { return .unknown }
        return .clock(result)
    }

    /// Foundation can return the same first and last match for a repeated
    /// minute when the rollback is half an hour or starts off the hour.
    static func uniqueMinute(hour:Int, minute:Int, on day:Date, in cal:Calendar) -> Date? {
        var wanted = cal.dateComponents([.year,.month,.day],from:day)
        wanted.hour = hour
        wanted.minute = minute
        wanted.second = 0
        // A nonexistent minute may be normalized into a different hour.
        guard let result = cal.date(from:wanted),
              cal.dateComponents([.year,.month,.day,.hour,.minute,.second],from:result) == wanted
        else { return nil }
        // A different offset represents this exact wall time only if it
        // actually applies at the corresponding alternate instant.
        let zone = cal.timeZone
        let offset = zone.secondsFromGMT(for:result)
        for seconds in [-86_400.0, 86_400.0] {
            let other = zone.secondsFromGMT(for:result.addingTimeInterval(seconds))
            if other == offset { continue }
            let alternate = result.addingTimeInterval(TimeInterval(offset - other))
            if zone.secondsFromGMT(for:alternate) == other { return nil }
        }
        return result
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
struct MeetingSearchIndex: Sendable {
    struct Document: Sendable {
        let hit: MeetingSearchHit
        let title: String
        let body: String
        // Both views display whole seconds, while evidence still refers to
        // the original row at full precision. Keep nil distinct from 00:00.
        private let clockSecond: Int32?
        let ascii: Bool
        var transcriptStart: Double? { clockSecond.map(Double.init) }

        init(hit:MeetingSearchHit, title:String, body:String, transcriptStart:Double? = nil) {
            if let start = transcriptStart, start >= 0, start < Double(Int32.max) {
                clockSecond = Int32(start)
            } else {
                clockSecond = nil
            }
            self.hit = hit
            self.title = title
            self.body = body
            // The normalized body always includes the normalized title.
            self.ascii = body.utf8.allSatisfy { $0 < 128 }
        }

        func score(_ phrase: String, terms: [String]) -> Int? {
            guard !phrase.isEmpty else { return 0 }
            if title == phrase { return 6 }
            if title.hasPrefix(phrase) { return 5 }
            // Literal matching is sufficient only for normalized ASCII.
            // Keep Unicode grapheme matching for all other text.
            let literal = ascii && phrase.utf8.allSatisfy { $0 < 128 }
            func contains(_ text:String, _ query:String) -> Bool {
                literal ? text.range(of:query,options:.literal) != nil : text.contains(query)
            }
            if contains(title,phrase) { return 4 }
            let single = terms.count == 1 && terms[0] == phrase
            if !single && terms.allSatisfy({ contains(title,$0) }) { return 3 }
            if hit.kind == .people { return nil }
            if contains(body,phrase) { return 2 }
            return !single && terms.allSatisfy({ contains(body,$0) }) ? 1 : nil
        }
    }
    let meeting: MeetingListItem
    private(set) var documents: [Document]
    private(set) var personalTasks: [MeetingSearchHit] = []
    // Preserve exact instants from older personal cards only for editing.
    // An unresolved clock must never suggest a new appointment.
    private(set) var unresolvedPersonalClocks: [UUID:Date] = [:]
    let group: MeetingActionGroup?
    // Reuse only on the matching saved meeting screen. These are the source
    // excerpts, including ones that may still need review. Only clear evidence
    // can enter searchable overview documents below.
    private(set) var storageVersion: UUID?

    /// The initial write and timing-only updates change the file token, but
    /// never the text, people or notes used by the index.
    func savedCopy(version: UUID?) -> Self {
        var copy = self
        copy.storageVersion = version
        return copy
    }
    let overviewPassages: [LocalBrief.DigestPassage]?
    // These remain notes in search and exports until verified. The phone can
    // show them in Actions without promoting a disputed deadline or speaker.
    let suggestions: [MeetingSearchHit]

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

    /// A transcript edit invalidates all derived text until the new version
    /// has been checked. Never carry the old title, tasks or excerpts forward.
    init(pendingEdit record: ReviewRecord) {
        self.init(record, updating:true, reuse:nil, title:nil)
    }

    /// A display-only overlay does not change the words, voice IDs or evidence.
    /// Rebuild the searchable labels and source revision, not the same excerpts.
    init(displayEdit record: ReviewRecord, previous: MeetingSearchIndex, alias:Bool) {
        let sameFile = previous.meeting.id == record.id && previous.storageVersion != nil &&
            previous.storageVersion == record.storageVersion
        self.init(record, updating:false, reuse:sameFile ? previous.overviewPassages : nil,
                  title:sameFile && alias ? previous.meeting.title : nil)
    }

    init(_ record: ReviewRecord) {
        self.init(record, updating:false, reuse:nil, title:nil)
    }

    fileprivate init(_ record:ReviewRecord, positions:HistorySelections) {
        let (title,passages) = positions.load(record)
        self.init(record,updating:false,reuse:passages,title:title)
    }

    private init(_ record: ReviewRecord, updating:Bool, reuse:[LocalBrief.DigestPassage]?, title:String?) {
        let snapshot = record.snapshot
        let pending = updating && snapshot.validated == nil
        let passages = pending ? nil : (reuse ?? snapshot.displayPassages)
        self.overviewPassages = passages
        self.storageVersion = record.storageVersion
        let hint = pending ? MeetingTopic.dateTitle(record.date, timeZone:record.timeZone) : title
        let item = snapshot.item(passages:passages,titleHint:hint,updating:pending)
        self.meeting = item
        let view = snapshot.view, lines = view.lines
        var docs = [Document](), tasks = [MeetingSearchHit](), suggestions = [MeetingSearchHit]()
        let ids = snapshot.speakerIDs
        docs.reserveCapacity(1 + lines.count + ids.count + (snapshot.validated?.items.count ?? 0))
        let meetingKey = item.id.uuidString, source = record.sourceRevision
        var speakerKeys = [String:String]()
        let labels = Dictionary(uniqueKeysWithValues:ids.enumerated().map {
            ($0.element,view.names[$0.element] ?? "Speaker \($0.offset+1)")
        })
        func add(_ kind: MeetingSearchKind, key: String, title: String, detail: String, turnIDs: [String],
                 entry: SummaryEntry? = nil, owner: String? = nil, transcriptStart:Double? = nil) {
            let hit = MeetingSearchHit(id:"\(meetingKey)/\(kind.rawValue)/\(key)",meeting:item,kind:kind,
                title:title,detail:detail,turnIDs:turnIDs,entry:entry,ownerName:owner,dueDate:nil,source:source)
            let titleKey = Self.normalize(title)
            // A name merely spoken in a transcript or its title is never
            // indexed as a participant or linked to a different person's voice.
            let body: String
            if kind == .people {
                body = titleKey
            } else if kind == .transcript {
                let detailKey = speakerKeys[detail] ?? Self.normalize(detail)
                speakerKeys[detail] = detailKey
                body = titleKey+" "+detailKey
            } else {
                body = titleKey+" "+Self.normalize(detail)
            }
            docs.append(Document(hit:hit,title:titleKey,body:body,transcriptStart:transcriptStart))
            if kind == .actions { tasks.append(hit) }
            if kind == .notes, entry?.isActionCandidate == true, !turnIDs.isEmpty { suggestions.append(hit) }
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
        // With a generated lead these details are already searchable as
        // transcript rows. Avoid counting the same point as a second summary.
        let excerptNotes = snapshot.validated?.citedRows == [] ? passages : nil
        for passage in excerptNotes ?? [] where snapshot.clearEvidence(passage.ids) {
            add(.notes,key:"passage-\(passage.id)",title:passage.text,detail:"Overview",
                turnIDs:passage.ids.map { lines[$0-1].id })
        }
        if let summary = snapshot.validated {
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
                    add(.actions,key:"task-\(i)",title:entry.text,detail:wording,turnIDs:sources,
                        entry:entry,owner:owner)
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
            let label = person ?? (ReviewLine.identity(row.person) == nil ? "Unidentified" : "Speaker unconfirmed")
            let description = label + (row.uncertainWords ? " · Check wording" : "")
            add(.transcript,key:row.id,title:row.text,detail:description,turnIDs:[row.id],
                transcriptStart:row.timingKnown ? row.start : nil)
        }
        self.documents = docs
        self.suggestions = suggestions
        self.group = tasks.isEmpty ? nil : MeetingActionGroup(meeting:item,actions:Self.sortedActions(tasks))
        updatePersonalTasks(record,lines:lines)
    }

    /// Only local presentation merges authored and extracted rows. Export and
    /// connector callers continue to consume the verified meeting group.
    var localGroup: MeetingActionGroup? {
        guard !personalTasks.isEmpty else { return group }
        let rows = (group?.actions ?? []) + personalTasks
        return MeetingActionGroup(meeting:meeting,actions:Self.sortedActions(rows))
    }

    private static func sortedActions(_ rows: [MeetingSearchHit]) -> [MeetingSearchHit] {
        rows.enumerated().sorted {
            let a = $0.element.dueDate, b = $1.element.dueDate
            if a == b { return $0.offset < $1.offset }
            return (a ?? .distantFuture) < (b ?? .distantFuture)
        }.map(\.element)
    }

    /// Keep the searchable transcript and ranked excerpts. Personal entries
    /// always occupy the suffix and have no effect on the source revision.
    mutating func updatePersonalTasks(_ record: ReviewRecord, lines: [ReviewLine]) {
        if !personalTasks.isEmpty {
            documents.removeLast(personalTasks.count)
            personalTasks.removeAll(keepingCapacity:true)
            unresolvedPersonalClocks.removeAll(keepingCapacity:true)
        }
        guard meeting.id == record.id, !record.isPartial, record.gaps.isEmpty,
              let additions = record.personalTasks, !additions.isEmpty else { return }
        let positions = Dictionary(lines.enumerated().map { ($0.element.id,$0.offset+1) },
                                   uniquingKeysWith:{ _,_ in 0 })
        let source = record.sourceRevision
        var seen = Set<UUID>()
        for task in additions {
            let refs = task.turnIDs.compactMap { positions[$0] }
            guard seen.insert(task.id).inserted, !refs.isEmpty, refs.allSatisfy({ $0 > 0 }),
                  refs.count == task.turnIDs.count, Set(refs).count == refs.count,
                  ReviewRecord.PersonalTask.cleanTitle(task.title) == task.title else { continue }
            let due = task.dueText(in:meeting.timeZone)
            let entry = SummaryEntry(category:"task",text:task.title,owner:nil,due:due,
                                     evidence:refs,review:false,namedOwner:"You",personalID:task.id)
            let detail = due.map { "You · " + $0 } ?? "Added by you"
            let hit = MeetingSearchHit(id:"\(meeting.id.uuidString)/personal/\(task.id.uuidString)",
                meeting:meeting,kind:.actions,title:task.title,detail:detail,turnIDs:task.turnIDs,
                entry:entry,ownerName:"You",dueDate:nil,source:source)
            let key = Self.normalize(task.title)
            documents.append(Document(hit:hit,title:key,body:key+" "+Self.normalize(detail)))
            if task.includeTime, let saved = task.due, hit.duePrecision == .unknown {
                unresolvedPersonalClocks[task.id] = saved
            }
            personalTasks.append(hit)
        }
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

    /// A search runs in the original time zone of each meeting. Refresh
    /// when the first relevant calendar rolls over, including 23/25h days.
    /// Absolute dates are stable and need no wakeup.
    func nextRefresh(reference: Date, timeZones: Set<String>) -> Date? {
        if case .date(.some, _, _) = self { return nil }
        return timeZones.compactMap { name -> Date? in
            guard let zone = TimeZone(identifier:name) else { return nil }
            var cal = Calendar(identifier:.gregorian)
            cal.timeZone = zone
            guard let end = cal.dateInterval(of:.day, for:reference)?.end, end > reference else { return nil }
            return end
        }.min()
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


import NaturalLanguage

/// Display-only. Recompute from the current revision, including older saved meetings.
enum MeetingTopic {
    // Keep dates, status words, greetings and boilerplate out of the subject.
    private static let ignored: Set<String> = Set("""
        monday tuesday wednesday thursday friday saturday sunday today tomorrow yesterday tonight
        january february march april may june july august september october november december
        am pm time week month year day morning afternoon evening night noon next last date deadline
        kal aaj aajkal subah shaam baje tak ko ka ki ke main hai haan nahi और आज कल
        meeting group discussion conversation participants topic people guys gang everyone
        recording record audio transcript summary excerpts speaker unidentified review unavailable
        thanks thank hello hey hi okay ok alright good test testing stop start thing things nothing um uh hmm mhm
        something stuff work update updates issue issues plans decision decisions steps
        discuss discussed discussing talk talking somebody someone actually basically literally really
        yeah yes sure cool great fine exactly probably maybe definitely kind bit lot
        question questions idea ideas part point reply thread email
        approved agreed decided final confirmed cancelled canceled tentative pending dropped rejected
        """.split(whereSeparator: \.isWhitespace).map(String.init))
        .union(MeetingDue.weekdays.flatMap { $0 })

    private static let regionalFiller = ignored.union("""
        aajkal kal parso parson pehle maine hum mujhe mera meri ham humara hoon hun kar karke karo hua hui gaya
        gayi gai ho hai hain is iska us ye yeh woh jo par pe ke liye se ko mein mai aur ki kya kaun abhi
        liya diya karna karni karne karenge bol bhej le lay de dena karte baat karein baje subah dopahar
        paanch panch das shaam sham raat ek do teen chaar chhe saat aath nau gyarah barah haan ha nahi nahin
        nhi toh agar shayad kab phir please thank humein hamein namaste taiyar tay pakka confirm approval approve
        aap tum badle jagah book call share send submit ready check prepare fix
        milte milenge मिलते मिलेंगे होगी होगा
        this that yes there team we have our can tomorrow the a an will i need to from for by not if should and or
        be ordering going asked there would probably maybe shall once said has before who make soon only at was
        करते है हैं था थे किया करना करनी करने कर करेंगे करें से भी हाँ हां नहीं क्या कौन कोई चाहिए होना वाला वाली
        एक दो तीन चार पाँच पांच छह सात आठ नौ दस ग्यारह बारह बजे तक को का के की आज कल परसों इस अगले शाम सुबह दोपहर रात
        मैं में तुम आप लिए पर अब हम हमारी अपनी पहले चलो नमस्ते अभी मुझे मिला मिल गई गया है भेज दे ले हो यह वह हमने
        पक्का तय बात दी दिया लिया हूँ हूं फिर नहीं शायद अगर नाम मेरा अच्छा धन्यवाद ठीक मंजूरी मंज़ूरी मंजूर मंज़ूर
        जगह बजाय बदले बैठ कर जमा कुछ जी क्या क्यों कभी करेंगे सकते सकती बुक मिल गया है
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let greetingWords:Set<String> = ["sabhi","sabko","doston","dosto","सभी","सबको","दोस्तों"]
    private static let regional = #"(?i)[\p{Devanagari}]|\b(?:ke liye|aaj hum|hai|hain|kaun|nahi|(?:kar|bhej|d)(?:u|oo)ng[ai]|(?:pe|par) baat|(?:sabko|sabhi) namaste|namaste (?:sabko|sabhi|doston?)|shaam|subah|tak|hoon)\b"#

    /// English part-of-speech tagging treats most Hindi words as names.
    /// Prefer an explicitly introduced subject and otherwise keep a short
    /// contiguous phrase around the task or decision, in its own script.
    private static func regionalSubject(_ text: String, introductionOnly: Bool = false) -> String? {
        guard text.range(of:regional, options:.regularExpression) != nil else { return nil }
        let cues = [
            #"(?i)(?:^|[.!?।]\s+)(?:आज हम|हम|aaj hum|aaj ham)\s+([^.!?।,]{2,54}?)(?=\s+(?:पर|के बारे में|pe|par|ke baare mein)\s+(?:बात|चर्चा|baat|discuss))"#,
            #"(?i)(?:^|[.!?।]\s+)(?:आज |aaj )?([^.!?।,]{2,54}?)(?=\s+(?:के लिए|ke liye|के बारे में|ke baare mein)\b)"#
        ]
        for pattern in cues {
            if let match = try? NSRegularExpression(pattern:pattern).firstMatch(in:text,range:NSRange(text.startIndex...,in:text)),
               let span = Range(match.range(at:1),in:text) {
                let subject = text[span]
                let tokens = subject.lowercased().split(separator:" ").map(String.init)
                if (1...6).contains(tokens.count), tokens.contains(where: { !regionalFiller.contains($0) }),
                   tokens.allSatisfy({ !ignored.contains($0) && !$0.contains(where:\.isNumber) }),
                   !regionalFiller.contains(tokens.first ?? "") {
                    return subject.prefix(1).uppercased() + subject.dropFirst()
                }
            }
        }
        guard !introductionOnly else { return nil }
        let verb = #"(?i)(?:[a-z]+(?:u|oo)ng[ai]|[\p{Devanagari}\p{M}]+(?:ू|ऊ)[ंँ]ग[ाी])$"#
        var best = [String](), phrase = [String]()
        func finish() {
            if phrase.count > best.count, phrase.count <= 5 { best = phrase }
            phrase.removeAll(keepingCapacity:true)
        }
        let clauses = text.split(whereSeparator: { ".?!।".contains($0) })
        for clause in clauses.prefix(10) {
            if clause.range(of:#"(?i)^\s*(?:मेरा नाम|mera naam|(?:मैं|main|mein) [^,]{1,32} (?:हूँ|हूं|hoon|hun)$)"#, options:.regularExpression) != nil { continue }
            let greeting = clause.localizedCaseInsensitiveContains("namaste") || clause.contains("नमस्ते")
            for piece in clause.split(whereSeparator: \.isWhitespace) {
                let token = piece.trimmingCharacters(in:.punctuationCharacters)
                if token.isEmpty || !token.allSatisfy(\.isLetter) || regionalFiller.contains(token.lowercased()) ||
                    (greeting && greetingWords.contains(token.lowercased())) ||
                    token.range(of:verb, options:.regularExpression) != nil { finish() }
                else { phrase.append(token) }
                if piece.last?.isPunctuation == true { finish() }
            }
            finish()
            if best.count > 1 { break }
        }
        let result = best.joined(separator:" ")
        guard (2...48).contains(result.count) else { return nil }
        return result.prefix(1).uppercased() + result.dropFirst()
    }

    // Preserve the real words and punctuation in the transcript. Ignore complete
    // opening self-introductions only when choosing an excerpt for a heading.
    private static let selfIntroduction = try! NSRegularExpression(pattern:
        #"(?i)(?:^|(?<=[.!?])\s+)(?:(?:hi|hey|hello|good (?:morning|afternoon|evening))(?: (?:everyone|team|all))?[,!. ]+)?"# +
        #"(?:i['’]m|i am|my name is) (?-i:\p{Lu}[\p{L}\p{M}’-]+(?: \p{Lu}[\p{L}\p{M}’-]+){0,2})(?=[.!?](?:\s|$)|$)"#)

    /// Extract a subject, never an instruction or a claim about the result.
    /// A generated phrase must also occur verbatim in the current transcript.
    private static func subject(_ text: String, supportedBy rows: [ReviewLine]? = nil) -> String? {
        guard !text.isEmpty else { return nil }
        if text.range(of:regional, options:.regularExpression) != nil {
            guard let phrase = regionalSubject(text),
                  rows?.contains(where: { $0.text.localizedCaseInsensitiveContains(phrase) }) != false else { return nil }
            return phrase
        }
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        let range = text.startIndex..<text.endIndex
        tagger.setLanguage(.english, range: range)
        var words = [String]()
        var seen = Set<String>()
        var single: String?
        var best: String?
        var previous = ""
        var explicitSubject = false
        var endsInNoun = false
        func finish() {
            defer { words.removeAll(keepingCapacity: true); endsInNoun = false }
            guard endsInNoun, (1...5).contains(words.count) else { return }
            let phrase = words.joined(separator: " ")
            guard (3...48).contains(phrase.count), phrase.lowercased() != "team" else { return }
            if let rows {
                let pattern = #"(?i)\b"# + NSRegularExpression.escapedPattern(for: phrase) + #"\b"#
                guard rows.contains(where: { $0.text.range(of: pattern, options: .regularExpression) != nil }) else { return }
            }
            let display = phrase.prefix(1).uppercased() + phrase.dropFirst()
            if words.count > 1 { best = display }
            else if single == nil, rows != nil || explicitSubject || !seen.insert(phrase.lowercased()).inserted {
                single = display
            }
        }
        tagger.enumerateTags(in: range, unit: .word, scheme: .lexicalClass, options: [.omitWhitespace]) { tag, span in
            let word = text[span].trimmingCharacters(in: .punctuationCharacters)
            let key = word.lowercased()
            let followsTopicCue = ["discuss", "discussed", "discussing", "about"].contains(previous)
            // Some nouns, e.g. "quote" in "supplier quote", are also verbs.
            let noun = tag == .noun || tag == .otherWord || (!words.isEmpty && key == "quote")
                || (key.hasSuffix("ing") && (followsTopicCue || previous == "on"))
            if (noun || tag == .adjective), !ignored.contains(key), word.allSatisfy(\.isLetter), !word.isEmpty {
                if words.isEmpty { explicitSubject = followsTopicCue }
                words.append(word)
                endsInNoun = noun
            } else {
                finish()
            }
            previous = key
            return best == nil
        }
        if best == nil { finish() }
        return best ?? single
    }

    static func title(overview:String?, decision:String?, task:String?, rows:[ReviewLine], blocked:Set<Int>, date:Date, timeZone:String) -> String {
        // Keep decoder artifacts out of the heading even in a mixed clip.
        // A caption disagreement alone may still have a usable subject.
        func degraded(_ line:ReviewLine) -> Bool { line.uncertainWords && line.decoderWarning == true }
        if !rows.isEmpty, rows.allSatisfy(degraded) { return dateTitle(date,timeZone:timeZone) }
        // A spoken introduction ("For the …, I'll …") names the meeting.
        // Confirming the first task should not rename it to that task's object.
        for row in rows.prefix(3) where !degraded(row) && LocalBrief.usableForTitle(row.text) {
            let intro = String(row.text.prefix(240))
            if let topic = regionalSubject(intro, introductionOnly:true) { return topic }
            if let range = intro.range(of:#"(?i)(?:^|[.!,]\s+)(?:for|about|regarding|let['’]s discuss|today we['’]re discussing)\s+(?:the\s+)?[\p{L} -]{3,55}(?=[,.:])"#,options:.regularExpression),
               let topic = subject(String(intro[range])) { return topic }
        }
        if let overview, let topic = subject(overview, supportedBy: rows) { return topic }
        if rows.count >= 24 || rows.lazy.map({ $0.text.utf8.count }).reduce(0,+) > 2_800 {
            // The first sentence in a long recording may be a greeting or a
            // side issue. Prefer a recurring phrase over an incidental task.
            let clean = LocalBrief.cleanTurns(ReviewLine.turns(rows))
            if let title = LocalBrief.recurringTitle(clean) { return title }
        }
        if let decision, let topic = subject(decision,supportedBy:rows) { return topic }
        if let task, let topic = subject(task,supportedBy:rows) { return topic }
        let eligible = rows.prefix(48).enumerated().filter { !degraded($0.element) && LocalBrief.usableForTitle($0.element.text) }
        let safe = eligible.filter { $0.offset < 40 && !blocked.contains($0.offset+1) && !$0.element.uncertainWords }.map(\.element)
        if let question = LocalBrief.cardQuestion(ReviewLine.turns(Array(safe.prefix(12)))),
           subject(question) != nil { return question }
        // Speech revisions can flag every turn, or split one sentence across
        // speakers. Use only the visible words, never private alternate readings.
        var excerpt = "", next = 0
        for (index,row) in eligible {
            // Missing rows must not fuse two unrelated fragments into a topic.
            if index != next { excerpt += ". " }
            let line = String(row.text.prefix(400))
            excerpt += selfIntroduction.stringByReplacingMatches(in:line,range:NSRange(line.startIndex...,in:line),withTemplate:".") + " "
            next = index + 1
            if excerpt.utf8.count >= 1800 && excerpt.count >= 1800 { break }
        }
        if let topic = subject(String(excerpt.prefix(1800))) { return topic }
        // A clearly introduced single noun beats the date only when there
        // isn't a stronger subject. “For the moment” is not a topic cue.
        for (index,row) in eligible where index < 3 {
            let intro = row.text.prefix(240)
            guard let range = intro.range(of:#"(?i)(?:^|[.!,]\s+)(?:regarding|about|let['’]s discuss|today we['’]re discussing)\s+(?:the\s+)?[\p{L}\p{M}]{3,48}(?=[,.:]|$)"#,options:.regularExpression) else { continue }
            let phrase = String(intro[range])
            if let topic = subject(phrase,supportedBy:[row]), phrase.lowercased().hasSuffix(topic.lowercased()) {
                return topic
            }
        }
        return dateTitle(date,timeZone:timeZone)
    }

    static func dateTitle(_ date:Date, timeZone:String) -> String {
        let formatter = DateFormatter()
        formatter.timeZone = TimeZone(identifier:timeZone) ?? .current
        formatter.setLocalizedDateFormatFromTemplate("dMMMjmm")
        return formatter.string(from:date)
    }
}
