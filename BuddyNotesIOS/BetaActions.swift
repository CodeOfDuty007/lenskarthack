// The reminder preview needs NSRemindersFullAccessUsageDescription to offer Add.
import Foundation
import SwiftUI
import CryptoKit

// Native editors receive only a task title and a suggested schedule. Task
// evidence and meeting identity never leave the app's local duplicate check.
struct BetaTaskFlow {
    enum Target: String, Hashable, Codable, Sendable { case calendar, reminder }
    enum Result: Sendable { case saved, cancelled, failed }
    enum ReviewKind: String {
        case question = "Open question"
        case unassigned = "Unassigned"
        case candidate = "Suggested task"

        init(_ note:SummaryEntry?) {
            guard let note else { self = .unassigned; return }
            if note.personalID != nil { self = .candidate }
            else if note.text.contains(where:{ "?？؟".contains($0) }), acceptedRequestTitle(note) == nil { self = .question }
            else { self = note.category.lowercased() == "open" ? .unassigned : .candidate }
        }
    }
    final class Request: Identifiable {
        let id = UUID()
        let target: Target
        let title: String
        let due: String?
        let suggestion: Suggestion

        init(target:Target, title:String, due:String?, suggestion:Suggestion) {
            self.target = target
            self.title = title
            self.due = due
            self.suggestion = suggestion
        }
    }
    var active: Request?
    private(set) var saved: Set<Target> = []

    static func clean(_ value: String) -> String {
        value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // LocalBrief keeps the original request beside a short, explicit answer
    // such as "I will do it tomorrow." Only an already confirmed task with
    // both adjacent sources can use the request as its concise task label.
    static func acceptedRequestTitle(_ note: SummaryEntry) -> String? {
        guard note.category == "task", !note.review, note.dateNeedsReview != true,
              ReviewLine.identity(note.owner) != nil, note.namedOwner == nil, note.evidence.count == 2,
              note.evidence[0] > 0, note.evidence[1] > note.evidence[0],
              note.evidence[1] - note.evidence[0] == 1,
              let mark = note.text.firstIndex(of:"?"), !note.text.contains(where:\.isNewline) else { return nil }
        let request = String(note.text[..<mark])
        let answer = String(note.text[note.text.index(after:mark)...])
        guard answer.first?.isWhitespace == true,
              let opening = request.range(of:#"(?i)^(?:can|could|will|would)\s+(?:you|someone|somebody|anyone)\s+(?:please\s+)?"#,
                                          options:.regularExpression) else { return nil }
        let acceptance = answer.range(of:#"(?i)^\s+(?:(?:yes|sure|okay|ok|absolutely|agreed),?\s+)?i(?:['’]ll|\s+(?:will|shall))\s+(?:do|take|handle|own|send|check|review)\s+(?:it|this|that)\b"#,
                                     options:.regularExpression)
        let task = clean(String(request[opening.upperBound...]))
        let words = task.split(separator:" ")
        // A date proposed by the requester cannot set or contradict the
        // respondent's own deadline. Keep such exchanges for a source check.
        guard words.count > 1, !words.contains(where:{ MeetingDateQuery(String($0)) != nil }),
              task.range(of:#"(?i)[?.!;:।？؟“”"]|n['’]t\b|\b(?:if|unless|or|no|not|never|maybe|instead|whether|said|asked|quoted|please|can|could|would|should|will|tonight|next|noon|midnight|kal|कल)\b"#,
                         options:.regularExpression) == nil else { return nil }
        // The entire answer must be the commitment and its own recorded
        // deadline. Extra questions, qualifications and quotes stay blocked.
        func deadline(_ text:String) -> String {
            clean(text).lowercased().trimmingCharacters(in:CharacterSet(charactersIn:".!।"))
                .replacingOccurrences(of:#"(?i)(?:^|,?\s+)(?:by|on|at)\s+"#,with:" ",options:.regularExpression)
                .replacingOccurrences(of:#"(\d)\s*([ap])\.?m$"#,with:"$1 $2m",options:.regularExpression)
                .trimmingCharacters(in:.whitespaces)
        }
        if let acceptance {
            guard deadline(String(answer[acceptance.upperBound...])) == deadline(note.due ?? "") else { return nil }
        } else {
            guard note.due == nil, LocalBrief.isShortAcceptance(answer) else { return nil }
        }
        guard let first = task.first else { return nil }
        return first.uppercased() + task.dropFirst()
    }

    // Status lookups don't need to format a calendar title for every task.
    static func isEligible(_ note: SummaryEntry, meeting: MeetingListItem) -> Bool {
        let owner = clean(note.owner ?? note.namedOwner ?? "").lowercased()
        guard !meeting.isPartial, !note.review, note.dateNeedsReview != true,
              ["task", "action"].contains(note.category.lowercased()),
              !note.evidence.isEmpty, note.evidence.allSatisfy({ $0 > 0 }),
              Set(note.evidence).count == note.evidence.count,
              (note.owner == nil) != (note.namedOwner == nil),
              !["", "?", "unidentified", "unknown", "unresolved", "speaker unconfirmed", "unassigned"].contains(owner),
              !clean(note.text).isEmpty, ReviewKind(note) == .candidate else { return false }
        return true
    }

    // The caller supplies a user-selected, validated task card. Only its
    // compact display title can enter an editor. Never pass the meeting title,
    // preview, source turns, participants, links, location or notes.
    static func taskTitle(_ note: SummaryEntry, meeting: MeetingListItem,
                          precision: MeetingDue.Precision? = nil) -> String? {
        guard isEligible(note,meeting:meeting) else { return nil }
        if note.personalID != nil { return ReviewRecord.PersonalTask.cleanTitle(note.text) }
        var card = note
        card.text = note.text.replacingOccurrences(
            of: #"(?i)^(?:perfect|great|yes|okay|ok|sure|agreed)[.,!]\s+(?=i(?:['’]ll|\s+will)\s+)"#,
            with: "", options: .regularExpression)
        // Keep the title in sync with the task row. A user can change the
        // time in either editor without leaving the old clock in the title.
        let due = precision ?? MeetingDue.precision(for:note,anchor:meeting.date,timeZone:meeting.timeZone)
        let title = clean(BetaTaskDeadline.displayTitle(card,meeting:meeting,precision:due))
        // A transcript excerpt or multi-sentence turn is never a useful
        // calendar title. Leave the user a neutral, editable suggestion.
        guard !title.isEmpty, title.count <= 120, !note.text.contains(where: { $0.isNewline }),
              title.range(of: #"[.!।]\s+|[?？؟“”"]|(?:^|\s)\S+://|(?:^|\s)\S+@\S+"#, options: .regularExpression) == nil else {
            return "Meeting follow-up"
        }
        return title
    }

    mutating func restore(_ targets: Set<Target>) {
        saved.formUnion(targets)
    }

    @discardableResult mutating func begin(_ target: Target, title: String, due: String?,
                                           suggestion: Suggestion = .init()) -> Bool {
        let text = Self.clean(title)
        guard active == nil, !saved.contains(target), !text.isEmpty else { return false }
        let wording = Self.clean(due ?? "")
        active = Request(target:target, title:text, due:wording.isEmpty ? nil : wording,
                         suggestion:suggestion)
        return true
    }

    @discardableResult mutating func finish(_ id: UUID, _ result: Result) -> Bool {
        guard let current = active, current.id == id else { return false }
        if result == .saved { saved.insert(current.target) }
        active = nil
        return true
    }

    static func canAskForReminders(_ purpose: Any?) -> Bool {
        guard let description = purpose as? String else { return false }
        return !clean(description).isEmpty
    }

    // Explain why an unconfirmed date needs a transcript check. This is
    // display-only and never assigns an appointment to an unreviewed note.
    static func needsDateReview(_ note:SummaryEntry?, meeting:MeetingListItem) -> Bool {
        guard var note else { return false }
        if note.dateNeedsReview == true { return true }
        guard !clean(note.due ?? "").isEmpty else { return false }
        note.review = false
        return MeetingDue.precision(for:note,anchor:meeting.date,timeZone:meeting.timeZone) == .unknown
    }

    enum Schedule: String, CaseIterable {
        case unscheduled = "No date"
        case day = "Date"
        case timed = "Time"

        // Keep date-only reminders floating. Only a confirmed clock carries
        // an absolute time and zone. An alarm requires a separate opt-in.
        func components(for choice: Date, zone: TimeZone) -> DateComponents? {
            guard self != .unscheduled else { return nil }
            var gregorian = Calendar(identifier:.gregorian)
            gregorian.timeZone = zone
            var fields: Set<Calendar.Component> = [.year,.month,.day]
            if self == .timed { fields.formUnion([.hour,.minute]) }
            var components = gregorian.dateComponents(fields, from: choice)
            components.calendar = gregorian
            components.timeZone = self == .timed ? zone : nil
            // DateComponents has no bit for which side of a repeated local
            // hour was selected. Never move an alert silently by an hour.
            if self == .timed {
                guard let hour = components.hour, let minute = components.minute,
                      let first = gregorian.date(bySettingHour:hour,minute:minute,second:0,of:choice,
                                                 matchingPolicy:.strict,repeatedTimePolicy:.first),
                      first == gregorian.date(bySettingHour:hour,minute:minute,second:0,of:choice,
                                              matchingPolicy:.strict,repeatedTimePolicy:.last),
                      (0..<60).contains(choice.timeIntervalSince(first)) else { return nil }
            }
            return components
        }
    }

    struct Suggestion {
        let schedule: Schedule
        let start: Date?
        let end: Date?
        let zone: TimeZone

        init() { schedule = .unscheduled; start = nil; end = nil; zone = .current }

        init(note: SummaryEntry, meeting: MeetingListItem, precision: MeetingDue.Precision? = nil) {
            guard !meeting.isPartial, let location = TimeZone(identifier:meeting.timeZone) else {
                self.init()
                return
            }
            switch precision ?? MeetingDue.precision(for:note,anchor:meeting.date,timeZone:meeting.timeZone) {
            case .unknown: self.init()
            case .day(let day):
                var civil = Calendar(identifier:.gregorian)
                civil.timeZone = location
                guard let interval = civil.dateInterval(of:.day,for:day) else {
                    self.init()
                    return
                }
                self.init(schedule:.day,start:interval.start,end:interval.end,zone:location)
            case .clock(let date):
                self.init(schedule:.timed,start:date,end:date.addingTimeInterval(30*60),zone:location)
            }
        }

        private init(schedule: Schedule, start: Date, end: Date, zone: TimeZone) {
            self.schedule = schedule
            self.start = start
            self.end = end
            self.zone = zone
        }

        // Calendar stores an all-day event as a floating civil date. Preserve
        // the intended day when the phone has moved since the meeting.
        func eventRange(in current: TimeZone) -> (start: Date, end: Date)? {
            guard let start, let end else { return nil }
            guard schedule == .day else { return (start, end) }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            let fields: Set<Calendar.Component> = [.year, .month, .day]
            let day = calendar.dateComponents(fields, from: start)
            calendar.timeZone = current
            guard let local = calendar.date(from:day), calendar.dateComponents(fields,from:local) == day,
                  let interval = calendar.dateInterval(of:.day,for:local) else { return nil }
            return (interval.start,interval.end)
        }

        func label(due: String?) -> String {
            guard let start else { return due ?? "No date stated" }
            var format = Date.FormatStyle().weekday(.abbreviated).day().month(.abbreviated).year()
            if schedule == .timed { format = format.hour().minute() }
            format.timeZone = zone
            let name = schedule == .timed ? " " + (zone.abbreviation(for:start) ?? zone.identifier) : ""
            let detail = schedule == .day ? BetaTaskDeadline.dayDetail(due) : nil
            return start.formatted(format) + name + (detail.map { " · " + $0 } ?? "")
        }
    }
}

// One protected file per meeting. Neither the digest keys nor the destination
// flags contain readable task text, people, calendar IDs or copies of notes.
@MainActor
final class BetaActionReceipts: ObservableObject {
    struct Key: Hashable {
        let meetingID: UUID
        let digest: String
        private(set) var previousDigests = [String]()

        // Retrieval hints are not part of the editor's identity.
        static func == (lhs:Self, rhs:Self) -> Bool {
            lhs.meetingID == rhs.meetingID && lhs.digest == rhs.digest
        }
        func hash(into hasher:inout Hasher) {
            hasher.combine(meetingID)
            hasher.combine(digest)
        }

        // The first parser stopped at "शाम" before minutes, and converted
        // "रात दो बजे" to "2 pm". Replaying that exact same sentence must
        // not reopen a completed task or offer its saved destinations again.
        // A corrected date from another turn is independent of the title.
        private static func stableDue(_ due:String?, title:String) -> String {
            guard let due else { return "" }
            guard due.hasSuffix("बजे") || due.contains(":") || due.lowercased().contains("baje") else { return due }
            let words = due.split(whereSeparator:\.isWhitespace)
            guard let i = words.firstIndex(where:{ LocalBrief.spokenPeriods.contains($0.lowercased()) }), i > 0,
                  let time = LocalBrief.spokenTime(words[i...].map { $0.lowercased() }[...]),
                  LocalBrief.mentionsDeadline(due,in:title) else { return due }
            if time.minute != nil { return words[...i].joined(separator:" ") }
            guard time.suffix == nil, time.hour < 12 else { return due }
            let end = ["को","ko"].contains(words[i-1].lowercased()) ? i-1 : i
            return words[..<end].joined(separator:" ") + " \(time.hour) pm"
        }

        init(meetingID: UUID, personalID: UUID) {
            self.init(meetingID:meetingID,evidence:[],title:"personal/"+personalID.uuidString,
                      due:nil,owner:nil,namedOwner:nil)
        }

        init(note: SummaryEntry, meeting: MeetingListItem) {
            if let id = note.personalID {
                // Neither an edited title nor an edited due date makes a new
                // personal task. Empty evidence is reserved for this namespace.
                self.init(meetingID:meeting.id,personalID:id)
                return
            }
            // Both turns identify an accepted request, but only its answer
            // identifies who committed. A label merge can make the requester
            // appear to be that speaker too. Keep both turns in the digest.
            var commitment = note
            if !meeting.combinedOwners.isEmpty, BetaTaskFlow.acceptedRequestTitle(note) != nil {
                commitment.evidence.removeFirst()
            }
            self.init(meetingID:meeting.id, evidence:note.evidence, title:note.text, due:note.due,
                      owner:meeting.receiptOwner(commitment), namedOwner:note.namedOwner)
            if let first = note.evidence.first, let pair = meeting.repeatedClocks[first], pair.current == note {
                var original = note
                original.evidence = [first]
                previousDigests = [original,pair.second].map {
                    Key(meetingID:meeting.id, evidence:$0.evidence, title:$0.text, due:$0.due,
                        owner:meeting.receiptOwner($0), namedOwner:$0.namedOwner).digest
                }
            }
        }

        init(meetingID: UUID, evidence: [Int], title: String, due: String?, owner: String?, namedOwner: String?,
             occurrence: Date? = nil) {
            self.meetingID = meetingID
            let occurrenceID = occurrence.map { String($0.timeIntervalSinceReferenceDate) } ?? ""
            let fields = [meetingID.uuidString,title,Self.stableDue(due,title:title),owner ?? "",namedOwner ?? "",occurrenceID] +
                evidence.sorted().map(String.init)
            var hash = SHA256()
            // Length prefixes keep names, dates and source boundaries distinct.
            for field in fields {
                let bytes = Data(field.precomposedStringWithCanonicalMapping.utf8)
                hash.update(data:Data("\(bytes.count):".utf8))
                hash.update(data:bytes)
            }
            digest = Data(hash.finalize()).base64EncodedString()
        }
    }

    static let shared = BetaActionReceipts(directory:URL.applicationSupportDirectory
        .appending(path:"BuddyBetaActionReceipts",directoryHint:.isDirectory))
    private typealias Entries = [String:Set<BetaTaskFlow.Target>]
    @Published private(set) var version = 0
    private let directory: URL
    private var cache: [UUID:Entries] = [:]
    private var removed = Set<UUID>()
    // One editor across all appearances of the same task, including another
    // app window. Only a matching ticket may release or complete that editor.
    // If SwiftUI removes its presenting row, the request can disappear
    // without a dismissal callback. The receipt store must not keep it open.
    private struct Editor {
        weak var request: BetaTaskFlow.Request?
    }
    private var active: [Key:Editor] = [:]
    private var writing = Set<Key>()

    /// Never race an in-flight system editor with a title change, new
    /// deadline or deletion in another window. A successful edit keeps
    /// previously completed exports and the task's stable status.
    func beginEdit(_ key:Key) -> Bool {
        guard active[key]?.request == nil, !removed.contains(key.meetingID) else { return false }
        return writing.insert(key).inserted
    }

    func endEdit(_ key:Key) { writing.remove(key) }

    func reserve(_ key: Key, request: BetaTaskFlow.Request) throws -> Bool {
        active = active.filter { $0.value.request != nil }
        guard !writing.contains(key), active[key] == nil, try !saved(for:key).contains(request.target) else { return false }
        active[key] = Editor(request:request)
        return true
    }

    func release(_ key: Key, id: UUID) -> Bool {
        guard active[key]?.request?.id == id else { return false }
        active[key] = nil
        return true
    }

    func isCurrent(_ key: Key, id: UUID) -> Bool {
        active[key]?.request?.id == id && !removed.contains(key.meetingID)
    }

    init(directory: URL) { self.directory = directory }

    private func path(_ id: UUID) -> URL {
        let digest = SHA256.hash(data:Data(("beta-receipt/" + id.uuidString).utf8))
            .map { String(format:"%02x",$0) }.joined()
        return directory.appendingPathComponent(digest).appendingPathExtension("receipt")
    }

    private static func missing(_ error: Error) -> Bool {
        let value = error as NSError
        return value.domain == NSCocoaErrorDomain &&
            [CocoaError.Code.fileReadNoSuchFile.rawValue,CocoaError.Code.fileNoSuchFile.rawValue].contains(value.code)
    }

    private func entries(_ id: UUID) throws -> Entries {
        guard !removed.contains(id) else { throw CocoaError(.fileNoSuchFile) }
        if let existing = cache[id] { return existing }
        let decoded: Entries
        do { decoded = try JSONDecoder().decode(Entries.self,from:Data(contentsOf:path(id))) }
        catch {
            guard Self.missing(error) else { throw error }
            decoded = [:]
        }
        guard decoded.allSatisfy({ Data(base64Encoded:$0.key)?.count == 32 && !$0.value.isEmpty }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        cache[id] = decoded
        return decoded
    }

    func saved(for key: Key) throws -> Set<BetaTaskFlow.Target> {
        let rows = try entries(key.meetingID)
        var targets = rows[key.digest] ?? []
        for previous in key.previousDigests { targets.formUnion(rows[previous] ?? []) }
        return targets
    }

    private func exclude(_ url: URL) throws {
        var target = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try target.setResourceValues(flags)
    }

    // Called only after a user-confirmed system save. Preserve session state
    // even if the protected file cannot be written, and report that failure.
    func record(_ target: BetaTaskFlow.Target, for key: Key) throws {
        var rows = try entries(key.meetingID)
        rows[key.digest,default:[]].insert(target)
        cache[key.meetingID] = rows
        version &+= 1
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        try exclude(directory)
        let data = try JSONEncoder().encode(rows)
        let location = path(key.meetingID)
        #if os(iOS)
        try data.write(to:location,options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:location,options:.atomic)
        #endif
        try exclude(location)
    }

    @discardableResult static func clear(meetingID: UUID) -> Bool {
        shared.remove(meetingID)
    }

    @discardableResult func remove(_ id: UUID) -> Bool {
        removed.insert(id)
        active = active.filter { $0.key.meetingID != id }
        cache.removeValue(forKey:id)
        version &+= 1
        do { try FileManager.default.removeItem(at:path(id)); return true }
        catch { return Self.missing(error) }
    }
}


#if os(iOS) && canImport(EventKit) && canImport(EventKitUI) && !APP_EXTENSION
import EventKit
import EventKitUI
import UIKit

@MainActor
struct BetaActionMenu: View {
    @AppStorage("buddy.beta.calendar") private var showCalendar = true
    @AppStorage("buddy.beta.reminders") private var showReminders = true
    private let title: String
    private let due: String?
    private let suggestion: BetaTaskFlow.Suggestion
    private let key: BetaActionReceipts.Key
    private let sourceCurrent: () -> Bool
    @ObservedObject private var receipts = BetaActionReceipts.shared
    @ObservedObject private var tasks = BetaTaskState.shared
    @State private var flow = BetaTaskFlow()
    @State private var issue: String?
    @State private var editorIssue: String?
    @State private var blocked = false

    @State private var ticket: UUID?

    init(note: SummaryEntry, meeting: MeetingListItem, sourceCurrent: @escaping () -> Bool = { true }) {
        self.sourceCurrent = sourceCurrent
        let precision = MeetingDue.precision(for:note,anchor:meeting.date,timeZone:meeting.timeZone)
        title = BetaTaskFlow.taskTitle(note,meeting:meeting,precision:precision) ?? ""
        due = note.due
        suggestion = .init(note:note,meeting:meeting,precision:precision)
        key = BetaActionReceipts.Key(note:note,meeting:meeting)
    }

    var body: some View {
        if Bundle.main.bundleURL.pathExtension != "appex",
           Bundle.main.object(forInfoDictionaryKey:"NSExtension") == nil,
           !BetaTaskFlow.clean(title).isEmpty, showCalendar || remindersAvailable {
            let active = tasks.canSchedule(key)
            HStack(spacing:4) {
                if blocked {
                    Button {
                        restore()
                        if blocked {
                            issue = "Couldn’t check previous saves. Unlock your iPhone and try again."
                        }
                    } label: {
                        Label("Retry",systemImage:"arrow.clockwise").font(.footnote)
                            .frame(minWidth:44,minHeight:44).contentShape(Rectangle())
                    }
                    .accessibilityLabel("Retry Calendar and Reminders status")
                } else {
                    if showCalendar && (active || flow.saved.contains(.calendar)) { control(.calendar) }
                    if remindersAvailable && (active || flow.saved.contains(.reminder)) {
                        control(.reminder)
                    }
                }
            }
            .fixedSize()
            .sheet(item:$flow.active, onDismiss: {
                releaseTicket(for:key)
                if let editorIssue {
                    issue = editorIssue
                    self.editorIssue = nil
                }
            }) { request in
                switch request.target {
                case .calendar:
                    BetaCalendarEditor(request:request) { finish(request,$0) }
                        .safeAreaInset(edge:.top,spacing:0) {
                            VStack(alignment:.leading,spacing:3) {
                                Text(request.suggestion.label(due:request.due))
                                    .font(.subheadline.weight(.medium)).lineLimit(2)
                                Group {
                                    switch request.suggestion.schedule {
                                    case .timed: Text("30 min suggested. Check the time and calendar.")
                                    case .day: Text("All-day suggestion. Choose a time if needed.")
                                    case .unscheduled: Text("Choose a date, time and calendar before adding.")
                                    }
                                }.font(.footnote).foregroundStyle(.secondary)
                            }
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .padding(.horizontal,20).padding(.vertical,10)
                            .background(.bar)
                        }
                        // Keep the pull-down gesture while the native editor loads.
                        .presentationDragIndicator(.visible)
                case .reminder:
                    BetaReminderReview(request:request, current: {
                        sourceCurrent() && receipts.isCurrent(key,id:request.id) && tasks.canSchedule(key)
                    }) {
                        finish(request,$0)
                    }
                }
            }
            .alert("Calendar and Reminders",isPresented:Binding(get:{ issue != nil },set:{ if !$0 { issue = nil } })) {
                Button("OK",role:.cancel) {}
            } message: { Text(issue ?? "") }
            .onAppear { restore() }
            .onChange(of:receipts.version) { _,_ in restore() }
            .onChange(of:active) { _,canSchedule in
                if !canSchedule, flow.active != nil {
                    editorIssue = "This task is no longer active. Check its status before adding it."
                    flow.active = nil
                }
            }
            .onChange(of:key) { old,_ in
                releaseTicket(for:old)
                flow = BetaTaskFlow()
                editorIssue = nil
                restore()
            }
            .onDisappear {
                if flow.active == nil { releaseTicket(for:key) }
            }
        }
    }

    private var remindersAvailable: Bool {
        showReminders && BetaTaskFlow.canAskForReminders(
            Bundle.main.object(forInfoDictionaryKey:"NSRemindersFullAccessUsageDescription"))
    }

    private func restore() {
        do {
            let saved = try receipts.saved(for:key)
            flow.restore(saved)
            blocked = false
        } catch {
            blocked = true
            flow.active = nil
        }
    }

    private func releaseTicket(for key: BetaActionReceipts.Key) {
        guard let id = ticket else { return }
        _ = receipts.release(key,id:id)
        ticket = nil
    }

    private func begin(_ target: BetaTaskFlow.Target) {
        restore()
        guard ticket == nil, !blocked, tasks.canSchedule(key) else { return }
        guard sourceCurrent() else {
            issue = "This task changed. Reopen it to use the latest title and date."
            return
        }
        // A day skipped entirely by the destination time zone must not
        // open an empty event that Calendar can substitute with today.
        if target == .calendar, suggestion.schedule == .day, suggestion.eventRange(in:.current) == nil {
            issue = "This date doesn’t exist in your current time zone. Check the deadline before adding it."
            return
        }
        guard flow.begin(target,title:title,due:due,suggestion:suggestion),
              let request = flow.active else { return }
        do {
            guard try receipts.reserve(key,request:request) else {
                flow.active = nil
                issue = "This task is already open or added. Check its other window."
                return
            }
            ticket = request.id
        } catch {
            flow.active = nil
            blocked = true
            issue = "Couldn’t verify whether this task was added. Unlock the phone and try again."
        }
    }

    private func finish(_ request: BetaTaskFlow.Request, _ result: BetaTaskFlow.Result) {
        guard flow.active?.id == request.id, ticket == request.id,
              receipts.release(key,id:request.id), flow.finish(request.id,result) else { return }
        // Keep this control disabled until the sheet dismisses. Otherwise
        // its onDismiss could release a new request after a rapid second tap.
        if result == .failed {
            editorIssue = "Couldn’t confirm the save. Check Calendar before trying again."
        } else if result == .saved {
            do { try receipts.record(request.target,for:key) }
            catch { editorIssue = "Saved, but the checkmark may disappear after reopening. Check the destination before adding again." }
        }
    }

    @ViewBuilder private func control(_ target: BetaTaskFlow.Target) -> some View {
        let calendar = target == .calendar
        let destination = calendar ? "Calendar" : "Reminders"
        if flow.saved.contains(target) {
            icon(calendar:calendar,saved:true)
                .accessibilityElement(children:.ignore)
                .accessibilityLabel("\(title), added to \(destination)")
        } else {
            Button {
                begin(target)
            } label: {
                icon(calendar:calendar,saved:false)
            }
            .buttonStyle(.plain)
            .disabled(flow.active != nil || ticket != nil)
            .accessibilityLabel("Add \(title) to \(destination)")
            .accessibilityHint("Review the suggestion before saving.")
        }
    }

    private func icon(calendar:Bool, saved:Bool) -> some View {
        Image(systemName:calendar ? "calendar" : "bell")
            .font(.system(size:17,weight:.medium))
            .frame(width:21,height:21)
            .overlay(alignment:.bottomTrailing) {
                Image(systemName:saved ? "checkmark.circle.fill" : "plus.circle.fill")
                    .font(.system(size:12,weight:.bold))
                    .background(Color(white:0.14),in:Circle()).offset(x:3,y:3)
            }
            .frame(width:36,height:36)
            .background(.white.opacity(saved ? 0 : 0.075),in:Circle())
            .foregroundStyle(Color(white:saved ? 0.7 : 0.93))
            .frame(width:44,height:44).contentShape(Rectangle())
    }
}

// iOS 17+ presents this editor out of process. Its own Add button performs
// the write. Only the delegate result indicates success. No calendar queries,
// permissions or programmatic event save.
@MainActor
private struct BetaCalendarEditor: UIViewControllerRepresentable {
    let request: BetaTaskFlow.Request
    let completion: (BetaTaskFlow.Result) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion) }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let editor = EKEventEditViewController()
        let store = context.coordinator.store
        let draft = EKEvent(eventStore:store)
        draft.title = request.title
        let suggestion = request.suggestion
        if let range = suggestion.eventRange(in:.current) {
            draft.isAllDay = suggestion.schedule == .day
            draft.timeZone = draft.isAllDay ? nil : suggestion.zone
            draft.startDate = range.start
            draft.endDate = range.end
        }
        editor.eventStore = store
        editor.event = draft
        editor.editViewDelegate = context.coordinator
        return editor
    }

    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, EKEventEditViewDelegate {
        let store = EKEventStore()
        private var completion: ((BetaTaskFlow.Result) -> Void)?
        init(_ completion: @escaping (BetaTaskFlow.Result) -> Void) { self.completion = completion }

        nonisolated func eventEditViewController(_ controller: EKEventEditViewController, didCompleteWith action: EKEventEditViewAction) {
            let result: BetaTaskFlow.Result
            switch action {
            case .saved: result = .saved
            case .canceled, .deleted: result = .cancelled
            @unknown default: result = .failed
            }
            Task { @MainActor in
                guard let callback = self.completion else { return }
                self.completion = nil
                callback(result)
            }
        }
    }
}

@MainActor
private struct BetaReminderReview: View {
    private let request: BetaTaskFlow.Request
    private let completion: (BetaTaskFlow.Result) -> Void
    private let current: () -> Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scene
    @Environment(\.dynamicTypeSize) private var size
    @State private var title: String
    @State private var schedule = BetaTaskFlow.Schedule.unscheduled
    @State private var choice: Date
    @State private var alertEnabled = false
    @State private var store: EKEventStore?
    @State private var list: EKCalendar?
    @State private var problem: String?
    @State private var requesting = false
    @State private var finished = false
    @State private var permission: Task<Void,Never>?

    init(request: BetaTaskFlow.Request, current: @escaping () -> Bool,
         completion: @escaping (BetaTaskFlow.Result) -> Void) {
        self.current = current
        self.request = request
        self.completion = completion
        _title = State(initialValue:request.title)
        _schedule = State(initialValue:request.suggestion.schedule)
        _choice = State(initialValue:request.suggestion.start ?? Date())
    }

    private var configured: Bool {
        BetaTaskFlow.canAskForReminders(Bundle.main.object(forInfoDictionaryKey:"NSRemindersFullAccessUsageDescription"))
    }

    private var selected: DateComponents? { schedule.components(for:choice, zone:request.suggestion.zone) }

    private var schedulePicker: some View {
        Picker("Schedule",selection:$schedule) {
            ForEach(BetaTaskFlow.Schedule.allCases,id:\.self) { value in
                Text(value.rawValue).tag(value)
            }
        }
    }

    var body: some View {
        let fields = selected
        let invalidTime = schedule == .timed && fields == nil
        let invalidAlert = alertEnabled && schedule == .timed && (fields?.date ?? .distantPast) <= Date()
        NavigationStack {
            Form {
                Section {
                    TextField("Reminder title", text:$title, axis:.vertical)
                        .lineLimit(1...5)
                        .accessibilityLabel("Reminder title")
                    if let due = request.due {
                        LabeledContent("Due as stated", value:due)
                            .font(.subheadline)
                    }
                } header: { Text("Task") }
                Section {
                    if size.isAccessibilitySize { schedulePicker.pickerStyle(.menu) }
                    else { schedulePicker.pickerStyle(.segmented) }
                    if schedule != .unscheduled {
                        DatePicker("Due", selection:$choice,
                                   displayedComponents:schedule == .timed ? [.date,.hourAndMinute] : [.date])
                            .environment(\.timeZone,request.suggestion.zone)
                    }
                    if schedule == .timed {
                        Toggle("Alert at due time",isOn:$alertEnabled)
                        if request.suggestion.zone.identifier != TimeZone.current.identifier {
                            Text(request.suggestion.zone.identifier).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if invalidTime {
                        Label("This local time occurs twice. Choose a different time.",systemImage:"clock")
                            .foregroundStyle(.secondary).font(.footnote)
                    } else if invalidAlert {
                        Label("Choose a future alert time.", systemImage:"clock")
                            .foregroundStyle(.secondary).font(.footnote)
                    }
                } header: { Text("Schedule") }
                Section {
                    if let list {
                        LabeledContent("List", value:list.title)
                    } else if requesting {
                        ProgressView("Waiting for Reminders")
                    } else if configured, EKEventStore.authorizationStatus(for:.reminder) == .denied,
                              let url = URL(string:UIApplication.openSettingsURLString) {
                        Button("Open Settings") { openURL(url) }
                    } else if configured, EKEventStore.authorizationStatus(for:.reminder) != .restricted {
                        let requested = EKEventStore.authorizationStatus(for:.reminder) != .notDetermined
                        Button(requested ? "Check access and list" : "Request Reminders access") {
                            checkAccess(ask:true)
                        }
                    }
                    if let problem {
                        Label(problem,systemImage:"exclamationmark.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } footer: {
                    if list != nil {
                        Text("Only the title and schedule will be saved. This list may sync or be shared through your account.")
                    } else if configured {
                        Text("Apple requires full Reminders access to add a task. Your existing reminders stay unread. You’ll review the list before saving.")
                    }
                }
            }
            .navigationTitle("New reminder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("Cancel") {
                        guard !finished else { return }
                        finished = true
                        permission?.cancel()
                        completion(.cancelled)
                    }
                }
                ToolbarItem(placement:.confirmationAction) {
                    Button("Add") { save() }
                        .disabled(finished || requesting || list == nil || invalidTime || invalidAlert || BetaTaskFlow.clean(title).isEmpty)
                }
            }
        }
        .onChange(of:schedule) { _,_ in alertEnabled = false }
        .onChange(of:scene) { _,phase in
            guard phase == .active, !finished, !requesting else { return }
            if let list, let store { _ = checkedList(list,in:store) }
            else { checkAccess(ask:false) }
        }
        .onAppear { checkAccess(ask:false) }
        .onDisappear { permission?.cancel() }
    }

    private func checkAccess(ask: Bool) {
        guard !finished, !requesting, current() else { return }
        problem = nil
        guard configured else {
            problem = "Reminders is unavailable in this build. No reminder was added."
            return
        }
        switch EKEventStore.authorizationStatus(for:.reminder) {
        case .fullAccess: prepareList(EKEventStore())
        case .notDetermined:
            guard ask else { return }
            requesting = true
            permission = Task { @MainActor in
                defer { requesting = false }
                guard !Task.isCancelled, !finished, current() else { return }
                let candidate = EKEventStore()
                do {
                    let permitted = try await candidate.requestFullAccessToReminders()
                    guard !Task.isCancelled, !finished, current() else { return }
                    if permitted { prepareList(candidate) }
                    else { problem = Self.denied }
                } catch {
                    guard !Task.isCancelled, !finished else { return }
                    problem = "Couldn’t request access. Check your Reminders settings and try again."
                }
            }
        case .restricted: problem = "This device restricts access to Reminders."
        case .denied: problem = Self.denied
        default: problem = "Full Reminders access is unavailable."
        }
    }

    private static let denied = "To add a reminder, allow access in Settings → Privacy & Security → Reminders, then try again."

    private func prepareList(_ candidate: EKEventStore) {
        guard EKEventStore.authorizationStatus(for:.reminder) == .fullAccess else {
            problem = Self.denied
            return
        }
        guard let destination = candidate.defaultCalendarForNewReminders(), destination.allowsContentModifications else {
            problem = "Choose a writable default list in Reminders, then try again."
            return
        }
        store = candidate
        list = destination
        problem = nil
    }

    // Recheck both when returning to the editor and on the actual Add tap.
    // If the chosen list changed, require an explicit recheck so a second
    // fast Add tap cannot write to a different, potentially shared list.
    private func checkedList(_ list:EKCalendar, in store:EKEventStore) -> EKCalendar? {
        guard configured, EKEventStore.authorizationStatus(for:.reminder) == .fullAccess else {
            self.list = nil
            self.store = nil
            problem = Self.denied
            return nil
        }
        guard let destination = store.defaultCalendarForNewReminders(),
              destination.allowsContentModifications else {
            self.list = nil
            self.store = nil
            problem = "The selected list is no longer writable. Check your default list."
            return nil
        }
        guard destination.calendarIdentifier == list.calendarIdentifier else {
            self.list = nil
            self.store = nil
            problem = "The default list changed. Check the new list before adding."
            return nil
        }
        return destination
    }

    private func save() {
        let text = BetaTaskFlow.clean(title)
        guard !finished, !requesting, !text.isEmpty, let list, let store else { return }
        guard current() else {
            problem = "This task is no longer active. No reminder was added."
            return
        }
        guard let destination = checkedList(list,in:store) else { return }
        let fields = selected
        guard schedule == .unscheduled || fields != nil else {
            problem = "Choose a different time. Nothing was added."
            return
        }
        if alertEnabled && schedule == .timed && (fields?.date ?? .distantPast) <= Date() {
            problem = "Choose a future time. Nothing was added."
            return
        }
        finished = true
        let reminder = EKReminder(eventStore:store)
        reminder.calendar = destination
        reminder.title = text
        if let fields {
            reminder.startDateComponents = fields
            reminder.dueDateComponents = fields
            if alertEnabled && schedule == .timed, let alert = fields.date {
                reminder.addAlarm(EKAlarm(absoluteDate:alert))
            }
        }
        do {
            try store.save(reminder,commit:true)
            completion(.saved)
        } catch {
            finished = false
            store.reset()
            self.list = nil
            self.store = nil
            problem = "Reminders couldn’t confirm the save. Check the list before trying again."
        }
    }
}
#else
struct BetaActionMenu: View {
    init(note: SummaryEntry, meeting: MeetingListItem) {}
    var body: some View { EmptyView() }
}
#endif
