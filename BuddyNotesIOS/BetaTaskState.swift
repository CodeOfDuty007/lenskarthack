import Foundation
import SwiftUI
import CryptoKit

/// Resolve relative wording once against the saved meeting, then compare
/// the result with the current day in that same time zone.
struct BetaTaskDeadline {
    enum Window: Int, CaseIterable {
        case overdue, today, tomorrow, upcoming, undated, review, completed

        var heading: String {
            switch self {
            case .overdue: "Overdue"
            case .today: "Today"
            case .tomorrow: "Tomorrow"
            case .upcoming: "Upcoming"
            case .undated: "No set date"
            case .review: "Needs review"
            case .completed: "Completed"
            }
        }
    }

    let title: String
    let label: String
    let window: Window
    var late: Bool { window == .overdue }

    init(hit:MeetingSearchHit, now:Date = Date(), locale:Locale = .current) {
        guard let note = hit.entry else {
            title = hit.title
            label = "No date"
            window = .undated
            return
        }
        self = Self(note:note,meeting:hit.meeting,now:now,locale:locale)
    }

    init(note:SummaryEntry, meeting:MeetingListItem, now:Date = Date(), locale:Locale = .current) {
        let due = MeetingDue.precision(for:note,anchor:meeting.date,timeZone:meeting.timeZone)
        title = Self.displayTitle(note,meeting:meeting,precision:due)
        guard let zone = TimeZone(identifier:meeting.timeZone), let date = due.date else {
            label = MeetingPresentation.date(note)
            window = .undated
            return
        }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = zone
        window = Self.window(due,calendar:calendar,now:now)
        let relative = window == .today || window == .tomorrow ||
            (window == .overdue && calendar.isDate(date,inSameDayAs:now))
        var day = Date.FormatStyle().locale(locale).day().month(.abbreviated)
        if !calendar.isDate(date,equalTo:now,toGranularity:.year) { day = day.year() }
        day.timeZone = zone
        let name = relative ? (window == .tomorrow ? "Tomorrow" : "Today") : date.formatted(day)
        if case .clock = due {
            var time = Date.FormatStyle().locale(locale).hour().minute()
            time.timeZone = zone
            let suffix = TimeZone.current.secondsFromGMT(for:date) == zone.secondsFromGMT(for:date)
                ? "" : " " + (zone.abbreviation(for:date) ?? zone.identifier)
            label = name + " at " + date.formatted(time) + suffix
        } else {
            label = name + (Self.dayDetail(note.due).map { " · " + $0 } ?? "")
        }
    }

    static func window(_ precision:MeetingDue.Precision, calendar:Calendar, now:Date) -> Window {
        guard let date = precision.date else { return .undated }
        if case .clock = precision, date < now { return .overdue }
        let today = calendar.startOfDay(for:now)
        if date < today { return .overdue }
        if calendar.isDate(date,inSameDayAs:today) { return .today }
        if let tomorrow = calendar.date(byAdding:.day,value:1,to:today),
           calendar.isDate(date,inSameDayAs:tomorrow) { return .tomorrow }
        return .upcoming
    }

    /// Only called for a parsed day. "Friday morning" and "Friday at five"
    /// have useful wording but neither establishes a specific alarm time.
    static func dayDetail(_ due:String?) -> String? {
        let words = (due ?? "").split(whereSeparator:\.isWhitespace)
        guard let first = words.first?.lowercased() else { return nil }
        if first == "tonight" && words.count == 1 { return "night" }
        let count = first == "day" ? 3 : (["this","इस"].contains(first) ? 2 : 1)
        let rest = words.dropFirst(count).joined(separator:" ")
        return rest.isEmpty ? nil : rest
    }

    static func displayTitle(_ note:SummaryEntry, meeting:MeetingListItem,
                             precision:MeetingDue.Precision) -> String {
        if note.personalID != nil { return note.text }
        if let title = BetaTaskFlow.acceptedRequestTitle(note) { return title }
        let text = MeetingPresentation.actionTitle(note)
        let value = text.trimmingCharacters(in:CharacterSet(charactersIn:".!।"))
        // The shared presentation already removes an exact repeated due
        // phrase. Matching a day alone could also erase a different time.
        guard case .clock = precision, let day = note.due?.split(whereSeparator:\.isWhitespace).first?.lowercased()
        else { return value.isEmpty ? text : value }
        // The parsed deadline can omit a comma or "at", e.g. the spoken
        // "tomorrow at 4 pm" is stored as "tomorrow 4 pm". Check only the
        // short trailing phrase. Keep punctuation within the task itself.
        let words = value.split { $0.isWhitespace || $0 == "," }
        for i in words.indices.suffix(12) where i > 0 {
            let word = words[i].lowercased()
            let preposition = ["on","by","at"].contains(word)
            guard preposition || word == day else { continue }
            let suffix = words[(preposition ? i+1 : i)...]
            var candidate = note
            candidate.due = suffix.joined(separator:" ")
            if MeetingDue.precision(for:candidate,anchor:meeting.date,timeZone:meeting.timeZone) != precision {
                // The parser also binds a leading clock in "by noon on Monday".
                guard word == "by" || word == "at",
                      let start = suffix.firstIndex(where:{ $0.lowercased() == day }) else { continue }
                var clock = suffix[..<start]
                if clock.last?.lowercased() == "on" { clock = clock.dropLast() }
                guard !clock.isEmpty else { continue }
                candidate.due = (suffix[start...] + clock).joined(separator:" ")
                guard MeetingDue.precision(for:candidate,anchor:meeting.date,timeZone:meeting.timeZone) == precision
                else { continue }
            }
            let result = value[..<words[i].startIndex].trimmingCharacters(in:.whitespaces.union(.init(charactersIn:",")))
            if !result.isEmpty { return result }
        }
        return value.isEmpty ? text : value
    }
}

/// Private local status ledger. No meeting title, name, transcript, task text,
/// or contact identifier is stored. Each approved connector batch is one write.
@MainActor
final class BetaTaskState: ObservableObject {
    static let shared = BetaTaskState(directory: URL.applicationSupportDirectory
        .appending(path: "BuddyBetaTasks",directoryHint: .isDirectory))
    @Published private(set) var version = 0
    private let directory: URL
    private var file: URL { directory.appending(path:"state-v1.json") }
    private var deleted = Set<UUID>()
    private var cache: [String: Row]?
    private struct Row: Codable {
        let meeting: String
        var status: String
        var version: Int
        var reopen: String
    }
    private struct Key {
        let meeting: String
        let digest: String
        let previousDigests: [String]
    }
    typealias Change = (hit: MeetingSearchHit, expectedVersion: Int, status: String, version: Int)

    init(directory: URL) { self.directory = directory }

    private func digest(_ id: UUID) -> String {
        Data(SHA256.hash(data: Data(("task-state/" + id.uuidString).utf8))).base64EncodedString()
    }

    private func key(_ note: SummaryEntry, _ item: MeetingListItem) -> Key? {
        guard !deleted.contains(item.id), BetaTaskFlow.isEligible(note,meeting:item) else { return nil }
        let receipt = BetaActionReceipts.Key(note:note,meeting:item)
        return Key(meeting:digest(item.id),digest:receipt.digest,previousDigests:receipt.previousDigests)
    }

    private func read() throws -> [String: Row] {
        if let cache { return cache }
        do {
            let rows = try JSONDecoder().decode([String:Row].self, from:Data(contentsOf:file))
            guard rows.allSatisfy({ key, row in
                Data(base64Encoded:key)?.count == 32 && Data(base64Encoded:row.meeting)?.count == 32 &&
                (1...BetaExchange.maxVersion).contains(row.version) && BetaExchange.statuses[row.status] != nil &&
                ["open","in_progress"].contains(row.reopen)
            }) else { throw CocoaError(.fileReadCorruptFile) }
            cache = rows
            return rows
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile {
            cache = [:]
            return [:]
        }
    }

    private func commit(_ rows: [String: Row]) throws {
        var folder = directory
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        let data = try JSONEncoder().encode(rows)
        #if os(iOS)
        try data.write(to:file,options:[.atomic,.completeFileProtection])
        #else
        try data.write(to:file,options:.atomic)
        #endif
        cache = rows
        version &+= 1
    }

    private func current(_ key: Key, in rows: [String: Row]) -> Row? {
        guard let row = rows[key.digest] else {
            // Never rewrite history on read. Explicitly conflicting old edits
            // cannot settle a merged task. Its next edit uses the current key.
            if !key.previousDigests.isEmpty {
                let old = key.previousDigests.compactMap { rows[$0] }
                guard old.allSatisfy({ $0.meeting == key.meeting }) else { return nil }
                if var latest = old.max(by:{ $0.version < $1.version }),
                   old.allSatisfy({ $0.status == latest.status }) {
                    if old.contains(where:{ $0.reopen != latest.reopen }) { latest.reopen = "open" }
                    return latest
                }
            }
            return Row(meeting:key.meeting,status:"open",version:1,reopen:"open")
        }
        return row.meeting == key.meeting ? row : nil
    }

    func state(note: SummaryEntry, meeting: MeetingListItem) -> (status:String, version:Int) {
        guard let key = key(note,meeting), let rows = try? read(),
              let row = current(key,in:rows) else { return ("unavailable",0) }
        return (row.status,row.version)
    }

    func isCompleted(note: SummaryEntry, meeting: MeetingListItem) -> Bool {
        state(note:note,meeting:meeting).status == "done"
    }

    func isCompleted(_ hit: MeetingSearchHit) -> Bool {
        guard let note = hit.entry else { return false }
        return isCompleted(note:note,meeting:hit.meeting)
    }

    // A different window may have completed or removed the task while an
    // editor was open. The destination receipt uses the same task digest.
    func canSchedule(_ task:BetaActionReceipts.Key) -> Bool {
        guard !deleted.contains(task.meetingID), let rows = try? read() else { return false }
        let key = Key(meeting:digest(task.meetingID),digest:task.digest,previousDigests:task.previousDigests)
        guard let row = current(key,in:rows) else { return false }
        return row.status == "open" || row.status == "in_progress"
    }

    func connectorState(_ hit: MeetingSearchHit) -> (status: String, version: Int) {
        guard hit.kind == .actions, let note = hit.entry,
              hit.source.meeting == hit.meeting.id, !hit.turnIDs.isEmpty else { return ("unavailable",0) }
        return state(note:note,meeting:hit.meeting)
    }

    private func advanced(_ row: Row, to next: String) -> Row? {
        guard row.version < BetaExchange.maxVersion, row.status != next,
              BetaExchange.statuses[next] != nil else { return nil }
        var result = row
        result.status = next
        result.version += 1
        if row.status != "done" { result.reopen = row.status }
        return result
    }

    /// Remote changes were authorized when the owner linked their agent.
    /// Recheck every version here, including repeated updates to one action.
    @discardableResult func applyConnectorChanges(_ changes:[Change]) -> Bool {
        guard !changes.isEmpty, var rows = try? read() else { return false }
        for change in changes {
            let hit = change.hit
            guard hit.kind == .actions,
                  hit.source.meeting == hit.meeting.id, !hit.turnIDs.isEmpty,
                  let note = hit.entry, let key = key(note,hit.meeting) else { return false }
            guard let row = current(key,in:rows), row.version == change.expectedVersion,
                  let next = advanced(row,to:change.status), next.version == change.version else { return false }
            rows[key.digest] = next
        }
        do { try commit(rows); return true } catch { return false }
    }

    @discardableResult func setStatus(_ value:String, note:SummaryEntry, meeting:MeetingListItem,
                                      expectedVersion:Int? = nil) -> Bool {
        guard let key = key(note,meeting), var rows = try? read(),
              let row = current(key,in:rows) else { return false }
        if row.status == value { return true }
        guard expectedVersion == nil || row.version == expectedVersion,
              let next = advanced(row,to:value) else { return false }
        rows[key.digest] = next
        do { try commit(rows); return true } catch { return false }
    }

    @discardableResult func toggle(note: SummaryEntry, meeting: MeetingListItem,
                                   expectedVersion:Int? = nil) -> Bool {
        guard let key = key(note,meeting), var rows = try? read(),
              let row = current(key,in:rows), expectedVersion == nil || row.version == expectedVersion,
              let next = advanced(row,to:row.status == "done" ? row.reopen : "done") else { return false }
        rows[key.digest] = next
        do { try commit(rows); return true } catch { return false }
    }

    @discardableResult func remove(_ id: UUID) -> Bool {
        let firstRemoval = deleted.insert(id).inserted
        let previous = version
        // Open tasks can have no saved status row. Invalidate their visible
        // controls even when there's no ledger write to publish.
        defer { if firstRemoval && version == previous { version &+= 1 } }
        guard let rows = try? read() else { return false }
        let token = digest(id)
        let remaining = rows.filter { $0.value.meeting != token }
        guard remaining.count != rows.count else { return true }
        do { try commit(remaining); return true } catch { return false }
    }

    @discardableResult static func clear(meetingID:UUID) -> Bool {
        let receipts = BetaActionReceipts.clear(meetingID:meetingID)
        return shared.remove(meetingID) && receipts
    }
}

/// Shared by the visible menu and the completion button's context menu.
@MainActor
struct BetaTaskStatusChoices: View {
    let status: String
    let select: (String) -> Void

    var body: some View {
        ForEach(["open","in_progress","done"],id:\.self) { value in
            Button {
                select(value)
            } label: {
                Label(BetaExchange.statuses[value] ?? value,systemImage:status == value ? "checkmark" : "circle")
            }.disabled(status == value || status == "unavailable")
        }
    }
}

/// Shared by meeting detail, search and the inbox. A second tap
/// restores the previous open/in-progress state. No outside app is changed.
@MainActor
struct BetaTaskCheck: View {
    let note: SummaryEntry
    let meeting: MeetingListItem
    @ObservedObject private var state = BetaTaskState.shared
    @State private var failed = false

    private let sourceCurrent: () -> Bool

    init(note: SummaryEntry, meeting: MeetingListItem, sourceCurrent: @escaping () -> Bool) {
        self.note = note
        self.meeting = meeting
        self.sourceCurrent = sourceCurrent
    }

    var body: some View {
        if BetaTaskFlow.isEligible(note,meeting:meeting) {
            let precision = MeetingDue.precision(for:note,anchor:meeting.date,timeZone:meeting.timeZone)
            let label = BetaTaskDeadline.displayTitle(note,meeting:meeting,precision:precision)
            let snapshot = state.state(note:note,meeting:meeting)
            let status = snapshot.status
            let done = status == "done"
            Button {
                failed = !sourceCurrent() || !state.toggle(note:note,meeting:meeting,expectedVersion:snapshot.version)
            } label: {
                Image(systemName: done ? "checkmark.circle.fill" :
                    (status == "in_progress" ? "circle.lefthalf.filled" :
                     (status == "unavailable" ? "exclamationmark.circle" : "circle")))
                    .font(.system(size:23,weight:.regular))
                    .foregroundStyle(Color.white.opacity(done ? 0.96 : 0.69))
                    .frame(width:44,height:44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(status == "unavailable")
            .sensoryFeedback(.selection,trigger:status)
            .contextMenu {
                BetaTaskStatusChoices(status:status) { next in
                    failed = !sourceCurrent() || !state.setStatus(next,note:note,meeting:meeting,expectedVersion:snapshot.version)
                }
            }
            .accessibilityLabel(status == "unavailable" ? label : (done ? "Reopen \(label)" : "Complete \(label)"))
            .accessibilityValue(BetaExchange.statuses[status] ?? "Status unavailable")
            .accessibilityHint("Changes the task status. Calendar and Reminders stay unchanged.")
            .accessibilityActions {
                if status != "unavailable" {
                    let next = status == "in_progress" ? "open" : "in_progress"
                    Button(next == "open" ? "Mark open" : "Mark in progress") {
                        failed = !sourceCurrent() || !state.setStatus(next,note:note,meeting:meeting,expectedVersion:snapshot.version)
                    }
                }
            }
            .alert("Task unchanged",isPresented:$failed) {
                Button("OK",role:.cancel) {}
            } message: {
                Text("Check its latest status, then try again with the phone unlocked.")
            }
        }
    }
}

extension BetaTaskState {
    enum Filter: String, CaseIterable { case all = "All", active = "Active", review = "Review", done = "Done" }

    /// Snapshot ledger state once per library or status change. Sorting,
    /// filtering and searching never read protected files or recompute IDs.
    struct Inbox {
        typealias Window = BetaTaskDeadline.Window
        struct Item {
            let hit: MeetingSearchHit
            let status: String
            let window: Window

            static func precedes(_ a:Self, _ b:Self) -> Bool {
                if a.window != b.window { return a.window.rawValue < b.window.rawValue }
                let left = a.hit, right = b.hit
                if left.dueDate != right.dueDate {
                    return (left.dueDate ?? .distantFuture) < (right.dueDate ?? .distantFuture)
                }
                if left.meeting.date != right.meeting.date { return left.meeting.date > right.meeting.date }
                // Stable sort keeps simultaneous actions in transcript order.
                if left.meeting.id == right.meeting.id { return false }
                return left.meeting.id.uuidString < right.meeting.id.uuidString
            }
        }

        struct Section: Identifiable {
            let id: String
            let window: Window?
            let meeting: MeetingListItem?
            let rows: [MeetingSearchHit]

            // Preserve deadline order even when meetings interleave. Show
            // the source again only after a different meeting or section.
            func meetingHeader(at index:Int) -> MeetingListItem? {
                guard window != nil, rows.indices.contains(index),
                      index == 0 || rows[index-1].meeting.id != rows[index].meeting.id else { return nil }
                return rows[index].meeting
            }
        }

        var now = Date()
        var refreshAt: Date?
        var items = [Item]()
        var active = 0, done = 0, review = 0, unavailable = 0

        private struct Search {
            let terms: [String]
            let date: MeetingDateQuery?
            let literal: String

            init(_ text:String) {
                let parts = text.split(whereSeparator:\.isWhitespace).map(String.init)
                literal = MeetingSearchIndex.normalize(text)
                // Consume the longest supported date even in a mixed search.
                // A free-text "2" also matches the year or day in "Dec 20, 2026".
                for count in stride(from:min(parts.count,3),through:1,by:-1) {
                    for start in 0...(parts.count-count) {
                        let span = start..<(start+count)
                        let phrase = parts[span].joined(separator:" ")
                        let day = phrase.lowercased() == "day after tomorrow"
                            ? .relative(2) : MeetingDateQuery(phrase)
                        guard let day else { continue }
                        // "Next Friday" has no single agreed date. Keep the
                        // wording searchable on unconfirmed suggestions.
                        if case .weekday = day, start > 0,
                           ["next","this","agle","अगले","इस"].contains(parts[start-1].lowercased()) { continue }
                        date = day
                        terms = Array(parts[..<span.lowerBound] + parts[span.upperBound...])
                        return
                    }
                }
                date = nil
                terms = parts
            }

            func matches(_ item:Item, now:Date, locale:Locale) -> Bool {
                let hit = item.hit
                // A weekday can be a literal part of a task the user wrote.
                // Keep a full-title match without relaxing mixed date queries.
                if date != nil, hit.entry?.personalID != nil, !terms.isEmpty,
                   literal == MeetingSearchIndex.normalize(hit.title) { return true }
                if let date {
                    guard let due = hit.dueDate, let zone = TimeZone(identifier:hit.meeting.timeZone) else {
                        return false
                    }
                    var cal = Calendar(identifier:.gregorian)
                    cal.timeZone = zone
                    switch date {
                    case .weekday(let day,false):
                        guard cal.component(.weekday,from:due) == day else { return false }
                    case .date(let year,let month,let day):
                        guard cal.component(.month,from:due) == month, cal.component(.day,from:due) == day,
                              year == nil || cal.component(.year,from:due) == year else { return false }
                    default:
                        guard let interval = date.interval(reference:now,timeZone:hit.meeting.timeZone),
                              due >= interval.start, due < interval.end else { return false }
                    }
                }
                guard !terms.isEmpty else { return true }
                var fields = [hit.title,hit.detail,hit.meeting.title,hit.ownerName ?? "",hit.entry?.due ?? "",
                              BetaExchange.statuses[item.status] ?? "",item.window.heading]
                if item.status == "review" { fields.append(BetaTaskFlow.ReviewKind(hit.entry).rawValue) }
                if let due = hit.dueDate, let zone = TimeZone(identifier:hit.meeting.timeZone) {
                    var style = Date.FormatStyle().locale(locale).weekday(.wide).month(.wide).day().year()
                    style.timeZone = zone
                    fields.append(due.formatted(style))
                }
                let text = fields.joined(separator:" ")
                return terms.allSatisfy { text.localizedStandardContains($0) }
            }
        }

        func sections(filter:Filter, byDate:Bool, query:String = "", locale:Locale = .current) -> [Section] {
            let search = Search(query)
            let visible = items.filter { item in
                switch filter {
                case .active: guard item.status == "open" || item.status == "in_progress" else { return false }
                case .done: guard item.status == "done" else { return false }
                case .review: guard item.status == "review" else { return false }
                case .all: break
                }
                return search.matches(item,now:now,locale:locale)
            }
            if byDate {
                let buckets = Dictionary(grouping:visible,by:\.window)
                return Window.allCases.compactMap { window in
                    guard let rows = buckets[window] else { return nil }
                    return Section(id:String(window.rawValue),window:window,meeting:nil,rows:rows.map(\.hit))
                }
            }
            // The first *visible* row establishes each meeting's position.
            // A completed deadline cannot pull a pending review to the top.
            var groups = Dictionary(grouping:visible,by:{ $0.hit.meeting.id })
            return visible.compactMap { row in
                let meeting = row.hit.meeting
                guard let rows = groups.removeValue(forKey:meeting.id) else { return nil }
                return Section(id:meeting.id.uuidString,window:nil,meeting:meeting,rows:rows.map(\.hit))
            }
        }
    }

    func inbox(_ original:[MeetingActionGroup], suggestions:[MeetingActionGroup] = [],
               now:Date = Date()) -> Inbox {
        var result = Inbox(now:now)
        let rows = try? read()
        var seen = Set<String>()
        for group in original {
            var calendar = Calendar(identifier:.gregorian)
            calendar.timeZone = TimeZone(identifier:group.meeting.timeZone) ?? .current
            let midnight = calendar.dateInterval(of:.day,for:now)?.end
            for hit in group.actions where hit.kind == .actions && hit.meeting.id == group.id {
                guard let entry = hit.entry, hit.source.meeting == group.id, !hit.turnIDs.isEmpty,
                      let key = key(entry,hit.meeting), seen.insert(hit.id).inserted else { continue }
                let status = rows.flatMap { current(key,in:$0) }?.status ?? "unavailable"
                switch status {
                case "done": result.done += 1
                case "unavailable": result.unavailable += 1
                default: result.active += 1
                }
                let precision = hit.duePrecision
                let window = status == "done" ? .completed :
                    BetaTaskDeadline.window(precision,calendar:calendar,now:now)
                result.items.append(.init(hit:hit,status:status,window:window))
                // Only wake the visible inbox for a meaningful change.
                if precision.date != nil, let midnight {
                    result.refreshAt = min(result.refreshAt ?? midnight,midnight)
                }
                if status != "done", case .clock(let due) = precision, due >= now {
                    let after = due.addingTimeInterval(1)
                    result.refreshAt = min(result.refreshAt ?? after,after)
                }
            }
        }
        for group in suggestions where !deleted.contains(group.id) {
            for hit in group.actions where hit.kind == .notes && hit.meeting.id == group.id {
                guard hit.entry?.isActionCandidate == true, hit.source.meeting == group.id,
                      !hit.turnIDs.isEmpty, seen.insert(hit.id).inserted else { continue }
                result.review += 1
                result.items.append(.init(hit:hit,status:"review",window:.review))
            }
        }
        result.items.sort(by:Inbox.Item.precedes)
        return result
    }

    func grouped(_ original:[MeetingActionGroup], filter:Filter) -> [MeetingActionGroup] {
        inbox(original).sections(filter:filter,byDate:false).compactMap { section in
            section.meeting.map { MeetingActionGroup(meeting:$0,actions:section.rows) }
        }
    }
}
