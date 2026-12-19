import SwiftUI

/// Presentation only. Source IDs, attribution, validation and revisions stay in
/// the product model. This never infers ownership or dates from transcript words.
enum MeetingPresentation {
    enum Group: String, CaseIterable {
        case decisions = "Decisions"
        case actions = "Actions"
        case open = "Open"
        case review = "Needs review"
        case dropped = "Dropped"
    }

    // Labels contain no private readings. A gap in the final transcript is
    // distinct from an empty meeting and never introduces a new speaker.
    static func reviewHeading(_ category: String) -> String {
        switch category {
        case "negation": return "A ‘no’ may be missing"
        case "weekday": return "Check the day"
        case "time": return "Check the time"
        case "number": return "Check the number"
        case "objectWord": return "Check the wording"
        case "unconfirmedSpeech": return "Speech may be missing"
        default: return "Check the transcript"
        }
    }

    static func reviewTime(_ start: Int?, _ end: Int?) -> String? {
        guard let start, start >= 0 else { return nil }
        let from = clock(Double(start) / 1_000)
        guard let end, end > start, start / 1_000 != end / 1_000 else { return from }
        return from + "–" + clock(Double(end) / 1_000)
    }

    static func reading(_ value: String, fallback: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : value
    }

    static func badge(_ id: String, among orderedIDs: [String]) -> String {
        guard id != "?", !id.isEmpty, let offset = orderedIDs.firstIndex(of: id) else { return "?" }
        if id.count == 1, let letter = id.first, letter.isASCII, letter.isUppercase { return id }
        return String(offset + 1)
    }

    /// A citation is one-based in this immutable turn order. When an ID is
    /// invalid, never silently turn an incomplete list into apparent evidence.
    static func sources(_ ids: [Int], in lines: [ReviewLine]) -> [Int] {
        guard !ids.isEmpty, ids.allSatisfy({ $0 > 0 && $0 <= lines.count }) else { return [] }
        return Set(ids).sorted()
    }

    static func citedTurnIDs(_ ids: [Int], in lines: [ReviewLine]) -> [String] {
        sources(ids, in: lines).map { lines[$0 - 1].id }
    }

    static func rowIndices(_ selectedIDs: [String], in lines: [ReviewLine]) -> [Int] {
        let wanted = Set(selectedIDs)
        return lines.indices.filter { wanted.contains(lines[$0].id) }
    }

    static func date(_ entry: SummaryEntry) -> String {
        if entry.dateNeedsReview == true { return "Date needs review" }
        let value = entry.due?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? "No date" : value
    }

    static func reviewMessage(_ line: ReviewLine) -> String? {
        let reason = line.reviewReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !reason.isEmpty { return reason }
        if line.voiceUnclear && line.uncertainWords { return "Check speaker and wording" }
        if line.voiceUnclear { return "Confirm speaker" }
        return line.uncertainWords ? "Check wording" : nil
    }

    static func group(_ entry: SummaryEntry, in lines: [ReviewLine],
                      speakerIDs: [String], partial: Bool) -> Group {
        let ids = sources(entry.evidence, in: lines)
        guard !partial, !entry.review, entry.dateNeedsReview != true, !ids.isEmpty,
              !ids.contains(where: { reviewMessage(lines[$0 - 1]) != nil })
        else { return .review }
        let named = !(entry.namedOwner?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let assigned = entry.owner != nil || named
        switch entry.category.lowercased() {
        case "decision": return .decisions
        case "task", "action":
            if let id = entry.owner {
                return !named && id != "?" && speakerIDs.contains(id) ? .actions : .review
            }
            return named ? .actions : .review
        case "open": return assigned ? .review : .open
        case "dropped": return .dropped
        default: return .review
        }
    }

    static func speaker(_ id: String, among orderedIDs: [String], aliases: [String: String]) -> String {
        guard id != "?", !id.isEmpty, let index = orderedIDs.firstIndex(of: id) else { return "Unidentified" }
        if let alias = aliases[id]?.trimmingCharacters(in: .whitespacesAndNewlines), !alias.isEmpty {
            return alias
        }
        return "Speaker \(index + 1)"
    }

    static func taskLike(_ entry: SummaryEntry) -> Bool {
        ["task", "action", "open"].contains(entry.category.lowercased()) ||
            (entry.category.lowercased() == "review" &&
             (entry.dateNeedsReview == true || entry.owner != nil || entry.namedOwner != nil))
    }

    static func taskInfo(_ entry: SummaryEntry, owner: String?) -> String {
        guard taskLike(entry) else {
            return entry.dateNeedsReview == true || entry.due != nil ? date(entry) : ""
        }
        let name = owner ?? (entry.category.lowercased() == "open" ? "Unassigned" : "Owner needs review")
        return "\(name)  ·  \(date(entry))"
    }

    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "Time unknown" }
        let s = Int(seconds)
        if s >= 3600 { return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) }
        return String(format: "%02d:%02d", s / 60, s % 60)
    }

    /// Presentation only. Never alter the source, infer a missing object or
    /// convert an uncertain, conditional or negative utterance into an order.
    static func actionTitle(_ entry: SummaryEntry) -> String {
        let original = entry.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["task", "action"].contains(entry.category.lowercased()),
              !entry.review, entry.dateNeedsReview != true, !original.contains("?"),
              entry.owner != nil || entry.namedOwner != nil else { return original }
        let wrapper = #"(?i)^(?:(?:yes|yeah|okay|ok|sure)[\s,.!]+)?i(?:['’]ll|\s+(?:will|shall))\s+"#
        var text = original.replacingOccurrences(of: wrapper, with: "", options: .regularExpression)
        if let named = entry.namedOwner?.trimmingCharacters(in: .whitespacesAndNewlines), !named.isEmpty {
            let name = NSRegularExpression.escapedPattern(for: named)
            text = text.replacingOccurrences(of: "(?i)^" + name + #"\s+will\s+"#, with: "", options: .regularExpression)
        }
        guard !text.isEmpty, text.range(of: #"(?i)^(?:not|never|only|probably|maybe|try|see if|be|have|no|if|unless|instead)\b"#,
                                        options: .regularExpression) == nil else { return original }
        if let due = entry.due?.trimmingCharacters(in: .whitespacesAndNewlines), !due.isEmpty {
            let exact = NSRegularExpression.escapedPattern(for: due)
            let tail = #"(?i)\s+(?:by|on|at)\s+"# + exact + #"[.!।]?$"#
            let shorter = text.replacingOccurrences(of: tail, with: "", options: .regularExpression)
            if !shorter.isEmpty { text = shorter }
        }
        guard let first = text.first, text != original else { return original }
        return first.uppercased() + text.dropFirst()
    }

    /// Only the sources of real tasks or decisions warrant speaker emphasis.
    /// Every uncertain turn remains available in the complete review filter.
    static func importantRows(_ lines: [ReviewLine], entries: [SummaryEntry]) -> Set<Int> {
        var rows = Set<Int>()
        for item in entries where item.category.lowercased() == "decision" || taskLike(item) {
            rows.formUnion(sources(item.evidence, in: lines).map { $0 - 1 })
        }
        return rows
    }

    struct Caption: Equatable {
        let before: String
        let incoming: String
        let after: String

        /// Work at grapheme boundaries. Keep exact spelling and whitespace,
        /// including a stable suffix after a mid-sentence ASR correction.
        init(previous: String, current: String) {
            let common = zip(previous, current).prefix { $0.0 == $0.1 }.count
            let oldTail = previous.dropFirst(common)
            let tail = current.dropFirst(common)
            let end = zip(oldTail.reversed(), tail.reversed()).prefix { $0.0 == $0.1 }.count
            before = String(current.prefix(common))
            incoming = String(tail.dropLast(end))
            after = String(tail.suffix(end))
        }
    }

    static func inkLevel(_ level: Float) -> CGFloat {
        guard level.isFinite else { return 0 }
        return sqrt(max(0, min(1, CGFloat(level) * 3.6)))
    }

    static func columnWidth(_ width: CGFloat) -> CGFloat {
        width >= 302 ? (width - 12) / 2 : max(0, width)
    }

    static func cards(width: CGFloat, heights: [CGFloat]) -> [CGRect] {
        let column = columnWidth(width)
        var bottom: [CGFloat] = [0, 16]
        return heights.map { height in
            let slot = width < 302 || bottom[0] <= bottom[1] ? 0 : 1
            let frame = CGRect(x: slot == 0 ? 0 : column + 12, y: bottom[slot],
                               width: column, height: max(0, height))
            bottom[slot] = frame.maxY + 12
            return frame
        }
    }

    /// A disputed promise can need attention even if its words and speakers
    /// were recognised correctly. Keep those source turns in the review filter.
    static func reviewRows(_ lines: [ReviewLine], entries: [SummaryEntry], speakers: [String]) -> [Int] {
        var rows = Set(lines.indices.filter { reviewMessage(lines[$0]) != nil })
        for entry in entries where group(entry, in: lines, speakerIDs: speakers, partial: false) == .review {
            rows.formUnion(sources(entry.evidence, in: lines).map { $0 - 1 })
        }
        return rows.sorted()
    }
}

#if os(iOS)

/// A single root. The host retains capture and the product retains the saved source of truth.
struct MeetingScreen: View {
    @ObservedObject var model: MeetingProduct
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("meetings.showGrid") private var grid = true
    @State private var browser = Browser.history
    @State private var searchOrigin = Browser.history
    @State private var query = ""
    @State private var filter = MeetingSearchKind.all
    @FocusState private var searching: Bool
    @State private var page = Page.transcript
    @State private var reviewOnly = false
    @State private var editing: EditRequest?
    @State private var choosingSpeaker: TurnSelection?
    @State private var evidenceIDs: [String] = []
    @State private var transcriptShown = false
    @State private var followsInitialResults = false
    @State private var returnToNote: Int?
    @State private var pendingDeletion: MeetingListItem?
    @State private var watchingDraft = true
    @State private var comparingReadings = false
    @State private var seenActionItems = Set<Int>()
    @State private var reportedActions = false
    @State private var seenSummaryItems = Set<Int>()
    @State private var reportedSummary = false

    private enum Browser { case history, search, inbox }
    private enum Page: String, CaseIterable {
        case summary = "Summary", tasks = "Tasks", transcript = "Transcript"
    }
    private typealias Display = MeetingPresentation
    private typealias Group = MeetingPresentation.Group
    private var canvas: Color { Color(white: 0.037) }
    private var surface: Color { Color(white: 0.111) }
    private var muted: Color { Color(white: 0.69) }
    private var pearl: Color { Color(white: 0.956) }
    private var warning: Color { Color(red: 0.92, green: 0.82, blue: 0.68) }
    private var roomy: Bool { typeSize.isAccessibilitySize }
    private var results: Bool { model.phase == .done }
    private var labels: [String] { model.speakerIDs }
    private var flagged: [Int] {
        Display.reviewRows(model.lines, entries: model.notesPanel?.items ?? [], speakers: labels)
    }
    private var notesReady: Bool { !(model.notesPanel?.citedRows?.isEmpty ?? true) }
    private var hasError: Bool { !model.alertText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    private func name(_ id: String) -> String {
        Display.speaker(id, among: labels, aliases: model.aliases)
    }

    private func owner(_ entry: SummaryEntry) -> String? {
        if let named = entry.namedOwner { return named }
        guard let speaker = entry.owner, labels.contains(speaker) else { return nil }
        return name(speaker)
    }

    private func stamp(_ line: ReviewLine) -> String {
        line.timingKnown ? Display.clock(line.start) : "Time unknown"
    }

    var body: some View {
        VStack(spacing: 0) {
            if hasError {
                ViewThatFits(in: .vertical) {
                    message(model.alertText)
                    ScrollView { message(model.alertText) }
                }
                    .frame(maxHeight: roomy ? 135 : 100)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 19).padding(.vertical, 6)
            }
            switch model.phase {
            case .idle: library
            case .recording: live
            case .asking, .processing: progress
            case .failed: failure
            case .done: detail
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(canvas.ignoresSafeArea())
        .foregroundStyle(pearl)
        .preferredColorScheme(.dark)
        .tint(pearl)
        .disabled(model.deletingID != nil)
        .overlay {
            if model.deletingID != nil {
                HStack(spacing: 9) {
                    ProgressView().controlSize(.small)
                    Text("Deleting meeting…").font(.subheadline.weight(.medium))
                }
                .padding().background(.regularMaterial, in: Capsule())
            }
        }
        .sheet(isPresented: $comparingReadings) {
            compareReadings
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(surface)
                .preferredColorScheme(.dark)
                .tint(pearl)
                .privacySensitive()
        }
        .sheet(item: $choosingSpeaker) { selection in
            SpeakerPicker(model: model, selection: selection).tint(pearl)
        }
        .sheet(item: $editing) { request in
            MeetingEditor(request: request) { value in
                guard model.phase == .done, model.meetingID == request.meeting else { return }
                switch request.target {
                case .name(let label):
                    model.rename(label, to: value)
                case .phrase(let id):
                    guard let index = model.lines.firstIndex(where: { $0.id == id }) else { return }
                    returnToNote = nil
                    model.editText(index, to: value)
                }
            }
            .tint(pearl)
            .presentationDetents([.medium, .large])
        }
        .onChange(of: model.phase, initial: true) { _, phase in
            pendingDeletion = nil
            searching = false
            if phase == .done {
                let focus = Display.citedTurnIDs(model.focusedRows, in: model.lines)
                evidenceIDs = focus
                page = focus.isEmpty && model.reviewing && model.notesPanel != nil && !model.isPartial
                    ? .summary : .transcript
                followsInitialResults = !model.reviewing && !model.isPartial
            } else {
                page = .transcript
                transcriptShown = false
                followsInitialResults = false
                evidenceIDs = []
                returnToNote = nil
                reviewOnly = false
                editing = nil
                choosingSpeaker = nil
                comparingReadings = false
                seenActionItems.removeAll()
                reportedActions = false
                seenSummaryItems.removeAll()
                reportedSummary = false
                watchingDraft = true
            }
        }
        .onChange(of: model.notesPanel) { _, next in
            guard next != nil, results else { return }
            if page == .summary {
                displayed("notes")
            } else if followsInitialResults && transcriptShown && editing == nil && !comparingReadings {
                page = .summary
            }
        }
        .confirmationDialog("Delete this meeting?", isPresented: deletionPresented,
                            titleVisibility: .visible, presenting: pendingDeletion) { item in
            Button("Delete meeting", role: .destructive) {
                pendingDeletion = nil
                guard (model.phase == .idle && model.history.contains { $0.id == item.id }) ||
                      (results && model.meetingID == item.id) else { return }
                model.delete(item.id)
            }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: { item in
            Text("“\(title(item))” · \(date(item))\nThis meeting and its notes will be removed from this iPhone. You can’t undo this.")
        }
    }

    private var deletionPresented: Binding<Bool> {
        Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
    }

    /// Record screen delivery after the matching view mounts, never when inference returns.
    private func displayed(_ stage: String) {
        guard !model.reviewing, let meeting = model.meetingID else { return }
        Task { @MainActor in
            await Task.yield()
            guard meeting == model.meetingID, results else { return }
            if stage == "transcript" {
                guard page == .transcript, !model.lines.isEmpty else { return }
                model.viewUpdated("transcript")
                transcriptShown = true
                if followsInitialResults, model.notesPanel != nil, editing == nil {
                    page = .summary
                }
            } else if page == .summary, model.notesPanel != nil {
                model.viewUpdated("notes")
            }
        }
    }

    // MARK: Library

    private var library: some View {
        VStack(spacing: 0) {
            switch browser {
            case .history: history
            case .search: search
            case .inbox: inbox
            }
        }
        .frame(maxWidth: 720, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if browser != .search { libraryDock }
        }
    }

    private var history: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Meetings")
                    .font(.largeTitle.bold()).tracking(-0.7)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !roomy {
                    circle(grid ? "list.bullet" : "square.grid.2x2",
                           grid ? "Show meetings as a list" : "Show meetings as a grid") {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.3)) { grid.toggle() }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 18)
            if model.history.isEmpty {
                empty("No meetings yet", "Ask everyone before you record. Your meetings and notes stay on this iPhone.")
            } else {
                ScrollView {
                    upNext
                    if grid && !roomy && model.history.count > 1 {
                        HistoryColumns {
                            ForEach(model.history) { item in
                                historyButton(item, card: true)
                            }
                        }
                        .padding(.horizontal, 16)
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(model.history) { item in
                                historyButton(item, card: grid && !roomy)
                                if !grid || roomy { Divider() }
                            }
                        }
                        .padding(.horizontal, 22)
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    @ViewBuilder
    private var upNext: some View {
        let next = Array(model.homeActions.prefix(roomy ? 1 : 2))
        if !next.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button { browser = .inbox } label: {
                    HStack {
                        Text("Up next").font(.title3.weight(.semibold)).tracking(-0.4)
                        Spacer()
                        Text("All actions").font(.subheadline.weight(.medium)).foregroundStyle(muted)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(.isHeader)
                ForEach(next) { hit in
                    if let task = hit.entry {
                        if next.first?.id != hit.id { Divider() }
                        taskRow(task, responsible: hit.ownerName, eligible: true,
                                link: sourceCount(hit.turnIDs.count), compact: true) {
                            model.open(hit)
                        }
                    }
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 16)
        }
    }

    private func title(_ item: MeetingListItem) -> String {
        let value = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "Meeting" : value
    }

    private func date(_ item: MeetingListItem) -> String {
        item.date.formatted(date: .abbreviated, time: .shortened)
    }

    private func shortDate(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        if cal.isDate(date, equalTo: .now, toGranularity: .year) {
            return date.formatted(.dateTime.month(.abbreviated).day())
        }
        return date.formatted(date: .abbreviated, time: .omitted)
    }

    private func historyButton(_ item: MeetingListItem, card: Bool) -> some View {
        Button { model.open(item.id) } label: {
            VStack(alignment: .leading, spacing: card ? 10 : 6) {
                Text(card ? shortDate(item.date) : date(item))
                    .font(.caption.weight(.medium)).monospacedDigit()
                    .foregroundStyle(muted)
                Text(title(item))
                    .font(.system(.headline, weight: .semibold)).tracking(-0.25)
                    .lineLimit(roomy ? nil : (card ? 3 : 2))
                    .fixedSize(horizontal: false, vertical: true)
                if !item.preview.isEmpty && item.preview != title(item) {
                    Text(item.preview)
                        .font(.subheadline)
                        .lineSpacing(2)
                        .foregroundStyle(Color(white: 0.79))
                        .lineLimit(roomy ? nil : (card ? 4 : 2))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if item.isPartial {
                    Text("Partial meeting").font(.caption.weight(.semibold)).foregroundStyle(warning)
                }
                let speakers = item.speakerCount == 1 ? "1 speaker" : "\(item.speakerCount) speakers"
                Text(item.speakerCount > 0 ? "\(Display.clock(item.duration)) · \(speakers)" : Display.clock(item.duration))
                    .font(.caption.weight(.medium)).monospacedDigit()
                    .foregroundStyle(muted)
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
            .padding(.horizontal, card ? 16 : 0)
            .padding(.vertical, card ? 18 : 16)
            .background(card ? surface : .clear, in: RoundedRectangle(cornerRadius: 23, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Delete meeting", systemImage: "trash", role: .destructive) { pendingDeletion = item }
        }
        .accessibilityHint("Opens the saved meeting.")
        .accessibilityAction(named: "Delete meeting") { pendingDeletion = item }
    }

    private var libraryDock: some View {
        VStack(spacing: 10) {
            if model.usesLegacyCount {
                Picker("Expected people", selection: $model.count) {
                    Text("2 people").tag(2)
                    Text("3 people").tag(3)
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 260)
            }
            if !model.canRecord || !model.readiness.isEmpty {
                Text(model.readiness.isEmpty ? "Recording unavailable" : model.readiness)
                    .font(.footnote)
                    .foregroundStyle(model.canRecord ? muted : warning)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            GlassEffectContainer(spacing: 10) {
                HStack(spacing: 12) {
                    circle("magnifyingglass", "Search meetings", size: 55) {
                        searchOrigin = browser
                        browser = .search
                    }
                    primary("Record", symbol: "mic.fill", enabled: model.canRecord) {
                        guard model.phase == .idle, model.canRecord else { return }
                        browser = .history
                        model.start()
                    }
                    .accessibilityHint("Start recording with everyone’s permission.")
                    circle(browser == .inbox ? "rectangle.stack" : "checklist",
                           browser == .inbox ? "Show meetings" : "Open action inbox", size: 55) {
                        browser = browser == .inbox ? .history : .inbox
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.top, 9).padding(.bottom, 8)
        .background(dockBackground)
    }

    private var dockBackground: some View {
        canvas.overlay(alignment: .top) {
            LinearGradient(colors: [canvas.opacity(0), canvas], startPoint: .top, endPoint: .bottom)
                .frame(height: 18)
                .offset(y: -18)
                .allowsHitTesting(false)
        }
        .ignoresSafeArea(edges: .bottom)
    }

    private func circle(_ systemName: String, _ label: String, size: CGFloat = 44,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: size > 44 ? 21 : 17, weight: .medium))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .accessibilityLabel(Text(label))
    }

    private func primary(_ title: String, symbol: String, enabled: Bool = true,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.headline.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .foregroundStyle(Color.black)
                .frame(maxWidth: .infinity, minHeight: 56)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(pearl).interactive(enabled), in: .capsule)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.46)
    }

    private func empty(_ heading: String, _ explanation: String) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                Text(heading).font(.title2.weight(.semibold))
                Text(explanation).font(.body).foregroundStyle(muted)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 310)
            .padding(.horizontal, 20)
            .padding(.bottom, 35)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: Find a meeting or commitment

    private func filterLabel(_ kind: MeetingSearchKind) -> String {
        switch kind {
        case .all: return "All"
        case .meetings: return "Meetings"
        case .people: return "People"
        case .notes: return "Notes"
        case .actions: return "Tasks"
        case .transcript: return "Transcript"
        }
    }

    private var search: some View {
        let hits = model.search(query, filter: filter)
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").foregroundStyle(muted)
                    TextField("Search words or dates", text: $query)
                        .focused($searching)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        .onSubmit { searching = false }
                    if !query.isEmpty {
                        Button { query = ""; searching = true } label: {
                            Image(systemName: "xmark.circle.fill").frame(width: 36, height: 44)
                        }
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(.leading, 16).padding(.trailing, 8)
                .frame(minHeight: 48)
                .glassEffect(.regular, in: .capsule)
                circle("xmark", "Close search") {
                    searching = false
                    browser = searchOrigin
                    query = ""
                    filter = .all
                }
            }
            .padding(.horizontal, 18).padding(.top, 14)
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(MeetingSearchKind.allCases) { kind in
                        let selected = filter == kind
                        Button {
                            filter = kind
                        } label: {
                            Text(filterLabel(kind))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(selected ? canvas : muted)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .background(selected ? pearl : surface, in: .capsule)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 18)
            }
            .scrollIndicators(.hidden)
            if hits.isEmpty {
                empty(query.isEmpty ? "Nothing here yet" : "No matches",
                      query.isEmpty ? "Record a meeting to search it here." : "Try a different word or filter.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(hits) { hit in
                            searchRow(hit)
                            if hit.kind != .actions { Divider() }
                        }
                    }
                    .padding(.horizontal, 22)
                }
                .id(filter.rawValue + query)
                .scrollDismissesKeyboard(.interactively)
            }
        }
        .onAppear { searching = true }
    }

    @ViewBuilder
    private func searchRow(_ hit: MeetingSearchHit) -> some View {
        let match = hit.dateMatchLabel ?? shortDate(hit.meeting.date)
        let card = hit.kind == .actions
        VStack(alignment: .leading, spacing: 5) {
            Text("\(filterLabel(hit.kind))  ·  \(match)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(muted)
            if hit.kind == .actions, let task = hit.entry {
                taskRow(task, responsible: hit.ownerName, eligible: true,
                        link: sourceCount(hit.turnIDs.count), compact: true) {
                    searching = false
                    model.open(hit)
                }
                Text(title(hit.meeting)).font(.caption).foregroundStyle(muted).lineLimit(1)
            } else {
                Button {
                    searching = false
                    model.open(hit)
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(hit.title).font(.headline).lineLimit(roomy ? nil : 2)
                        if !hit.detail.isEmpty {
                            Text(hit.detail).font(.subheadline).lineLimit(roomy ? nil : 3).foregroundStyle(muted)
                        }
                        if hit.kind != .meetings && hit.title != title(hit.meeting) && hit.detail != title(hit.meeting) {
                            Text(title(hit.meeting)).font(.caption).foregroundStyle(muted).lineLimit(1)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint(hit.turnIDs.isEmpty ? "Open meeting." : "Open the matching transcript turns.")
            }
        }
        .padding(.vertical, 13)
        .padding(.horizontal, card ? 14 : 0)
        .background(card ? surface : .clear, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .padding(.vertical, card ? 6 : 0)
    }

    private var inbox: some View {
        let groups = model.actionGroups
        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                circle("chevron.left", "Back to meetings") { browser = .history }
                Text("Actions")
                    .font(.title.bold())
                    .tracking(-0.6)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 18).padding(.top, 14)
            if groups.isEmpty {
                empty("No assigned tasks", "Confirmed tasks from your meetings will appear here, grouped by meeting.")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 28) {
                        ForEach(groups) { group in
                            VStack(alignment: .leading, spacing: 0) {
                                Button { model.open(group.meeting.id) } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 9) {
                                        Text(title(group.meeting))
                                            .font(.subheadline.weight(.medium)).lineLimit(roomy ? nil : 1)
                                        Spacer(minLength: 0)
                                        Text(shortDate(group.meeting.date))
                                            .font(.caption.weight(.medium)).layoutPriority(1)
                                        Image(systemName: "arrow.up.right")
                                            .font(.caption2.weight(.medium)).accessibilityHidden(true)
                                    }
                                    .foregroundStyle(muted)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(.isHeader)
                                ForEach(group.actions) { action in
                                    if let task = action.entry {
                                        Divider()
                                        taskRow(task, responsible: action.ownerName, eligible: true,
                                                link: sourceCount(action.turnIDs.count)) {
                                            model.open(action)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 22).padding(.vertical, 10)
                }
            }
        }
    }

    // MARK: Capture

    private var live: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                Text("Live transcript").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 4)
                InkLevel(level: model.meter, still: reduceMotion)
                Text(Display.clock(model.seconds))
                    .font(.body.weight(.medium)).monospacedDigit()
                    .foregroundStyle(muted)
                    .accessibilityLabel("Elapsed time")
                    .accessibilityValue(Display.clock(model.seconds))
            }
            .padding(.horizontal, 24)
            .padding(.top, 18).padding(.bottom, 22)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        StreamingWords(words: model.draft, still: reduceMotion)
                            .font(.system(.title2, design: .default, weight: .regular))
                            .lineSpacing(8)
                            .tracking(-0.22)
                            .foregroundStyle(model.draft.isEmpty ? muted : pearl)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Provisional transcript")
                            .accessibilityValue(model.draft.isEmpty ? "Listening" : model.draft)
                        Color.clear.frame(height: 1).id("draft-end").accessibilityHidden(true)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 6)
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { watchingDraft = false }
                }
                .onScrollGeometryChange(for: Bool.self) { metrics in
                    metrics.visibleRect.maxY >= metrics.contentSize.height - 12
                } action: { _, bottom in
                    if bottom { watchingDraft = true }
                }
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { old, height in
                    guard watchingDraft, height != old else { return }
                    withAnimation(reduceMotion || old == 0 ? nil : .easeOut(duration: 0.22)) {
                        proxy.scrollTo("draft-end", anchor: .bottom)
                    }
                }
                .onChange(of: model.draft, initial: true) { _, words in
                    if !words.isEmpty { model.viewUpdated("draft") }
                }
                .overlay(alignment: .bottom) {
                    if !watchingDraft && !model.draft.isEmpty {
                        Button {
                            watchingDraft = true
                            proxy.scrollTo("draft-end", anchor: .bottom)
                        } label: {
                            Label("Latest words", systemImage: "arrow.down")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 15)
                                .frame(minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                }
            }
            VStack(spacing: 14) {
                if model.usesLegacyCount && model.seconds >= 330 {
                    Text("Recording stops at 06:00").font(.footnote.weight(.medium)).foregroundStyle(warning)
                }
                primary("Stop", symbol: "stop.fill") { model.stop() }
                    .frame(maxWidth: 218)
                    .accessibilityHint("Finish this recording and prepare the transcript.")
            }
            .padding(.top, 22).padding(.bottom, 10)
        }
        .frame(maxWidth: 680)
    }

    private var progress: some View {
        VStack(spacing: 16) {
            ProgressView().controlSize(.regular)
            Text(model.subtitle).font(.title3.weight(.medium)).multilineTextAlignment(.center)
            if model.phase == .processing { waitIndicator }
        }
        .padding(.horizontal, 24)
    }

    private var waitIndicator: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            if let elapsed = model.waitSinceStop {
                Text(String(format: "%.1f s since Stop", elapsed))
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(muted)
            }
        }
    }

    private var failure: some View {
        VStack(spacing: 14) {
            empty("Meeting interrupted", model.subtitle)
            if model.canRetry {
                primary("Retry analysis", symbol: "arrow.clockwise") { model.retry() }
            }
            Button("Back to meetings") { model.ready() }
                .font(.headline).frame(minHeight: 44)
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
        .frame(maxWidth: 520)
    }

    private func message(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.circle")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(warning)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(warning.opacity(0.085), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: Meeting detail

    private var currentMeeting: MeetingListItem? {
        model.history.first { $0.id == model.meetingID }
    }

    private var detail: some View {
        VStack(spacing: 0) {
            detailHeader
            if model.isPartial {
                message("Partial meeting. Some words may be missing.")
                    .padding(.horizontal, 18).padding(.bottom, 8)
            }
            if page == .transcript { timeline } else { notes }
        }
        .frame(maxWidth: 720, maxHeight: .infinity)
        .safeAreaInset(edge: .bottom, spacing: 0) { detailDock }
    }

    private var detailHeader: some View {
        HStack(spacing: 12) {
            circle("chevron.left", "Back") { model.ready() }
            VStack(alignment: .leading, spacing: 2) {
                if let item = currentMeeting {
                    Text(item.date.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline.weight(.semibold))
                } else {
                    Text("Meeting").font(.headline)
                }
                let voices = model.voices == 1 ? "1 speaker" : "\(model.voices) speakers"
                Text(model.voices == 0 ? Display.clock(model.seconds) : "\(Display.clock(model.seconds))  ·  \(voices)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(muted)
            }
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            Spacer(minLength: 0)
            if model.canUndo {
                circle("arrow.uturn.backward", "Undo last edit") {
                    followsInitialResults = false
                    returnToNote = nil
                    model.undo()
                }
            }
            Menu {
                if !model.isPartial {
                    Button("Refresh notes", systemImage: "arrow.clockwise") { regenerate() }
                        .disabled(model.notesBusy)
                }
                let present = Set(model.lines.map(\.person))
                let assigned = labels.filter { present.contains($0) }
                if !assigned.isEmpty {
                    Menu("Rename this speaker", systemImage: "person.crop.circle") {
                        ForEach(assigned, id: \.self) { id in
                            Button(name(id)) { rename(id) }
                        }
                    }
                }
                if let item = currentMeeting {
                    Button("Delete meeting", systemImage: "trash", role: .destructive) {
                        pendingDeletion = item
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.headline)
                    .frame(width: 44, height: 44).contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.interactive(), in: .circle)
            .accessibilityLabel("Meeting options")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var detailDock: some View {
        HStack(spacing: 3) {
            ForEach(Page.allCases, id: \.self) { option in
                let selected = page == option
                Button {
                    followsInitialResults = false
                    reviewOnly = false
                    evidenceIDs = []
                    page = option
                } label: {
                    Text(option.rawValue)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .foregroundStyle(selected ? pearl : Color(white: 0.78))
                        .frame(maxWidth: .infinity, minHeight: 46)
                        .padding(.vertical, 1)
                        .background(selected ? Color.white.opacity(0.16) : Color.clear, in: .capsule)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(5)
        .glassEffect(.regular.interactive(), in: .capsule)
        .frame(maxWidth: 440)
        .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 8)
        .frame(maxWidth: .infinity)
        .background(dockBackground)
    }

    private func regenerate() {
        followsInitialResults = false
        returnToNote = nil
        evidenceIDs = []
        reviewOnly = false
        page = .summary
        model.regenerateNotes()
    }

    @ViewBuilder
    private var noteStatus: some View {
        if model.notesBusy {
            HStack(spacing: 12) {
                ProgressView().controlSize(.small)
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.notesStatus).font(.subheadline.weight(.medium))
                    waitIndicator
                }
            }
            .foregroundStyle(muted)
            .accessibilityElement(children: .combine)
        } else if !notesReady && !model.isPartial {
            VStack(alignment: .leading, spacing: 3) {
                Text(model.notesStatus.isEmpty ? "Notes unavailable. The transcript is saved." : model.notesStatus)
                    .font(.subheadline)
                    .foregroundStyle(muted)
                Button { regenerate() } label: {
                    Label("Retry notes", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 44)
                }
            }
        }
    }

    private var compareReadings: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Check wording").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Spacer()
                circle("xmark", "Close") { comparingReadings = false }
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 8)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    Text("The live caption and final transcript differ. Check nearby words before confirming. The live caption stays out of your notes.")
                        .font(.subheadline).foregroundStyle(muted)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(model.reviewItems) { item in
                        comparison(item)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 22).padding(.bottom, 26)
            }
        }
        .foregroundStyle(pearl)
    }

    private func comparison(_ item: SpeechReview) -> some View {
        let nearby = Display.rowIndices(item.nearby, in: model.lines)
        return VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(Display.reviewHeading(item.category))
                    .font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let time = Display.reviewTime(item.startMS, item.endMS) {
                    Text(time).font(.caption.monospacedDigit()).foregroundStyle(muted)
                }
            }
            readingRow("Live caption", value: Display.reading(item.draft, fallback: "No caption"))
            readingRow("Final transcript", value: Display.reading(item.final, fallback: "No matching words"))
            Button {
                followsInitialResults = false
                returnToNote = nil
                reviewOnly = false
                evidenceIDs = nearby.map { model.lines[$0].id }
                page = .transcript
                comparingReadings = false
            } label: {
                Label(nearby.isEmpty ? "Read transcript" : "Read nearby lines", systemImage: "text.alignleft")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .font(.subheadline.weight(.medium))
            .buttonStyle(.plain)
            if !model.lines.isEmpty && !model.isPartial {
                Button {
                    guard model.reviewItems.contains(item) else { return }
                    followsInitialResults = false
                    model.resolveReview(item.id)
                    if model.reviewItems.isEmpty { comparingReadings = false }
                } label: {
                    Text("Confirm current transcript").font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(pearl.opacity(0.105), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Clears this warning only. Keeps the current words. Can be undone.")
            }
        }
    }

    private func readingRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(muted)
            Text(verbatim: value).font(.body).fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var wordingBanner: some View {
        if let first = model.reviewItems.first {
            let count = model.reviewItems.count
            Button {
                followsInitialResults = false
                comparingReadings = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "text.magnifyingglass")
                    Text(count == 1 ? Display.reviewHeading(first.category) : "Check wording in \(count) places")
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }
                .foregroundStyle(warning)
                .frame(minHeight: 46)
                .padding(.horizontal, 14)
                .background(warning.opacity(0.085), in: RoundedRectangle(cornerRadius: 15))
            }
            .accessibilityHint("Compare the live caption and final transcript.")
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var reviewBanner: some View {
        let rows = flagged
        let count = rows.count
        if model.reviewItems.isEmpty && count > 0 && !reviewOnly && evidenceIDs.isEmpty {
            let important = Display.importantRows(model.lines, entries: model.notesPanel?.items ?? [])
            let tint = important.isDisjoint(with: rows) ? muted : warning
            Button {
                followsInitialResults = false
                returnToNote = nil
                reviewOnly = true
                page = .transcript
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: "exclamationmark.circle")
                    Text(count == 1 ? "1 turn needs review" : "\(count) turns need review")
                        .font(.subheadline.weight(.medium))
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                }
                .foregroundStyle(tint)
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .background(tint.opacity(0.085), in: RoundedRectangle(cornerRadius: 15))
            }
            .buttonStyle(.plain)
            .accessibilityHint("Review uncertain words and speaker labels.")
        }
    }

    private var notes: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 19) {
                    if page == .summary, let item = currentMeeting {
                        Text(title(item))
                            .font(.title.bold()).tracking(-0.7)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityAddTraits(.isHeader)
                    } else {
                        Text(page.rawValue)
                            .font(.title.bold()).tracking(-0.7)
                            .accessibilityAddTraits(.isHeader)
                    }
                    wordingBanner
                    reviewBanner
                    noteStatus
                    if model.isPartial {
                        Text("Only the transcript is available for this meeting.")
                            .font(.body).foregroundStyle(muted)
                        Button("Show transcript") { page = .transcript }.frame(minHeight: 44)
                    } else if let summary = model.notesPanel {
                        noteSections(summary)
                    }
                    if page == .summary { processingDetails }
                }
                .padding(.horizontal, 22).padding(.vertical, 16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(page)
            .onAppear {
                if page == .summary && model.notesPanel != nil { displayed("notes") }
                guard let index = returnToNote, let entries = model.notesPanel?.items,
                      entries.indices.contains(index) else { return }
                returnToNote = nil
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(index, anchor: .top)
                }
            }
        }
    }

    /// A mounted scroll view alone does not prove that its last task was seen.
    /// Count original, validated, on-screen task rows only, across both tabs.
    private func observedTask(_ index: Int?, required: Set<Int>) {
        guard model.onScreenUpdate != nil, !reportedActions, !model.reviewing,
              !model.isPartial, model.record?.revision == 0, notesReady,
              model.phase == .done, let id = model.meetingID else { return }
        if let index {
            guard required.contains(index) else { return }
            seenActionItems.insert(index)
        }
        if required.isSubset(of: seenActionItems) {
            reportedActions = true
            model.onScreenUpdate?(id, "actions")
        }
    }

    // -1 denotes the overview. A missing or disputed overview never counts.
    private func observedSummary(_ index: Int, required: Set<Int>) {
        guard model.onScreenUpdate != nil, !reportedSummary, !model.reviewing,
              !model.isPartial, model.record?.revision == 0, notesReady,
              model.phase == .done, page == .summary, let id = model.meetingID,
              required.contains(index) else { return }
        seenSummaryItems.insert(index)
        if required.isSubset(of: seenSummaryItems) {
            reportedSummary = true
            model.onScreenUpdate?(id, "summary")
        }
    }

    @ViewBuilder
    private func noteSections(_ summary: MeetingSummary) -> some View {
        let groups = Dictionary(grouping: summary.items.indices) { i in
            Display.group(summary.items[i], in: model.lines, speakerIDs: labels, partial: model.isPartial)
        }
        let expectedSummary = Set(groups[.decisions] ?? []).union([-1])
        let expectedTasks = Set((groups[.actions] ?? []) + (groups[.open] ?? []))
        let overview = Display.sources(summary.citedRows ?? [], in: model.lines)
        let uncertain = Set((groups[.review] ?? []).flatMap { summary.items[$0].evidence })
        let tentative = overview.contains { uncertain.contains($0) || Display.reviewMessage(model.lines[$0 - 1]) != nil }
        let order: [Group] = page == .tasks ? [.actions, .open, .review] : Group.allCases
        if page == .summary && !tentative && !overview.isEmpty {
            summaryText(summary, ids: overview)
                .onScrollVisibilityChange(threshold: 0.5) { visible in
                    if visible { observedSummary(-1, required: expectedSummary) }
                }
        }
        if page == .tasks && (groups[.actions] ?? []).isEmpty && (groups[.open] ?? []).isEmpty {
            Text("No confirmed tasks.").font(.body).foregroundStyle(muted)
                .onScrollVisibilityChange(threshold: 0.5) { visible in
                    if visible { observedTask(nil, required: expectedTasks) }
                }
        }
        ForEach(order, id: \.self) { group in
            let indices = (groups[group] ?? []).filter { i in
                page != .tasks || group != .review || Display.taskLike(summary.items[i])
            }
            let disputedOverview = page == .summary && group == .review && tentative && !overview.isEmpty
            if !indices.isEmpty || disputedOverview {
                VStack(alignment: .leading, spacing: 0) {
                    Text(group.rawValue)
                        .font(.title3.weight(.semibold)).tracking(-0.35)
                        .foregroundStyle(group == .review ? warning : pearl)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.bottom, 3)
                    if disputedOverview { summaryText(summary, ids: overview).padding(.vertical, 10) }
                    ForEach(indices, id: \.self) { index in
                        let note = summary.items[index]
                        let ids = Display.sources(note.evidence, in: model.lines)
                        if indices.first != index { Divider() }
                        if ids.isEmpty {
                            message("Supporting turns unavailable. Check the transcript.")
                        } else {
                            taskRow(note, responsible: owner(note), eligible: group == .actions,
                                    link: sourceLabel(ids)) {
                                showSources(ids, from: index)
                            }
                            .onScrollVisibilityChange(threshold: 0.5) { visible in
                                if visible {
                                    observedTask(index, required: expectedTasks)
                                    observedSummary(index, required: expectedSummary)
                                }
                            }
                            .id(index)
                        }
                    }
                }
            }
        }
    }

    private func summaryText(_ summary: MeetingSummary, ids: [Int]) -> some View {
        let text = summary.overview.split(whereSeparator: \.isWhitespace).dropLast(ids.count).joined(separator: " ")
        return Button { showSources(ids, from: nil) } label: {
            VStack(alignment: .leading, spacing: 10) {
                Text(text).font(.body).lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                sourceLink(sourceLabel(ids))
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Open all supporting turns.")
    }

    private func sourceCount(_ count: Int) -> String {
        count == 1 ? "1 source" : "\(count) sources"
    }

    private func sourceLabel(_ ids: [Int]) -> String {
        guard let first = ids.first, model.lines.indices.contains(first - 1) else { return "Sources" }
        return "\(sourceCount(ids.count))  ·  \(stamp(model.lines[first - 1]))"
    }

    private func sourceLink(_ text: String) -> some View {
        HStack(spacing: 5) {
            Text(text).font(.caption.weight(.medium)).monospacedDigit()
            Image(systemName: "arrow.up.right").font(.caption2.weight(.medium)).accessibilityHidden(true)
        }
        .foregroundStyle(muted)
    }

    private func showSources(_ ids: [Int], from note: Int?) {
        let linked = Display.citedTurnIDs(ids, in: model.lines)
        guard !linked.isEmpty else { return }
        followsInitialResults = false
        reviewOnly = false
        returnToNote = note
        evidenceIDs = linked
        page = .transcript
    }

    private func taskRow(_ note: SummaryEntry, responsible: String?, eligible: Bool,
                         link: String, compact: Bool = false,
                         open: @escaping () -> Void) -> some View {
        let isTask = Display.taskLike(note)
        let metadata = Display.taskInfo(note, owner: responsible)
        let owner = responsible ?? (note.category.lowercased() == "open" ? "Unassigned" : "Owner needs review")
        let due = Display.date(note)
        let label = eligible ? Display.actionTitle(note) : note.text
        let arrangement = roomy ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                                : AnyLayout(HStackLayout(alignment: .center, spacing: 10))
        return arrangement {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(label)
                        .font(eligible ? .headline.weight(.semibold) : .body)
                        .tracking(eligible ? -0.23 : 0)
                        .lineSpacing(2)
                        .lineLimit(compact && !roomy ? 2 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                    if isTask {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 7) {
                                Text(owner).foregroundStyle(muted)
                                Text("·").foregroundStyle(muted).accessibilityHidden(true)
                                Text(due).foregroundStyle(note.dateNeedsReview == true ? warning : pearl)
                            }
                            .fixedSize(horizontal: true, vertical: false)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(owner).foregroundStyle(muted)
                                Text(due).foregroundStyle(note.dateNeedsReview == true ? warning : pearl)
                            }
                        }
                        .font(.subheadline.weight(.medium))
                        .monospacedDigit()
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("Owner, \(owner). Due date, \(due)")
                    } else if !metadata.isEmpty {
                        Text(metadata).font(.subheadline).foregroundStyle(muted)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(link)
            .accessibilityHint("Open all supporting turns.")
        }
        .padding(.vertical, compact ? 9 : 13)
    }


    @ViewBuilder
    private var processingDetails: some View {
        if !model.details.isEmpty || model.visibleElapsed != nil || model.realTime != nil || model.elapsed != nil {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 7) {
                    if let finish = model.visibleElapsed, !model.isPartial {
                        Text(String(format: "First complete notes · %.2f s after Stop", finish))
                    }
                    if let draft = model.realTime {
                        Text(String(format: "First draft · %.2f s", draft))
                    }
                    if let transcript = model.elapsed {
                        Text(String(format: "Labelled transcript · %.2f s after Stop", transcript))
                    }
                    ForEach(Array(model.details.enumerated()), id: \.offset) { _, value in
                        Text(value)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.footnote.monospacedDigit()).foregroundStyle(muted)
            } label: {
                Text("Processing details").font(.subheadline.weight(.medium))
                    .foregroundStyle(muted).frame(minHeight: 44)
            }
        }
    }

    // MARK: Source-linked transcript

    private var visibleRows: [Int] {
        if !evidenceIDs.isEmpty { return Display.rowIndices(evidenceIDs, in: model.lines) }
        return reviewOnly ? flagged : Array(model.lines.indices)
    }

    private var timeline: some View {
        let rows = visibleRows
        let important = Display.importantRows(model.lines, entries: model.notesPanel?.items ?? [])
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 15) {
                if model.isPartial {
                    ForEach(Array(model.gaps.enumerated()), id: \.offset) { _, gap in
                        Text(gap).font(.subheadline.weight(.medium)).foregroundStyle(warning)
                    }
                }
                wordingBanner
                noteStatus
                if !evidenceIDs.isEmpty || reviewOnly {
                    HStack(spacing: 10) {
                        Text(reviewOnly ? "Needs review" : sourceCount(evidenceIDs.count))
                            .font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        Button("Full transcript") {
                            evidenceIDs = []
                            reviewOnly = false
                        }
                        .font(.subheadline).frame(minHeight: 44)
                    }
                } else {
                    reviewBanner
                }
                if rows.isEmpty && !model.notesBusy {
                    Text(reviewOnly ? "No more turns need review." : "No matching turns.")
                        .foregroundStyle(muted)
                }
                ForEach(rows, id: \.self) { index in
                    if model.lines.indices.contains(index) {
                        transcriptTurn(model.lines[index], at: index, important: important.contains(index))
                            .id(model.lines[index].id)
                            .onAppear {
                                if rows.first == index { displayed("transcript") }
                            }
                    }
                }
            }
            .padding(.horizontal, 23).padding(.vertical, 10)
        }
        .id(evidenceIDs)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { followsInitialResults = false }
        }
    }

    private func transcriptTurn(_ line: ReviewLine, at index: Int, important: Bool) -> some View {
        let unidentified = !labels.contains(line.person)
        let attention = important && line.voiceUnclear
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Button {
                    guard let meeting = model.meetingID else { return }
                    followsInitialResults = false
                    returnToNote = nil
                    choosingSpeaker = TurnSelection(meeting: meeting, turn: line.id)
                } label: {
                    HStack(spacing: 6) {
                        if attention {
                            Image(systemName: "exclamationmark.circle")
                                .font(.caption.weight(.medium)).accessibilityHidden(true)
                        }
                        Text(name(line.person)).font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(attention ? warning : muted)
                    .multilineTextAlignment(.leading)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Speaker, \(name(line.person))")
                .accessibilityHint(attention ? "Important turn. Confirm who spoke." : "Choose a speaker for this turn or rename a speaker.")
                Spacer(minLength: 4)
                Text(stamp(line))
                    .font(.footnote.weight(.medium)).monospacedDigit()
                    .foregroundStyle(muted)
                    .multilineTextAlignment(.trailing)
                    .layoutPriority(1)
            }
            if let reason = Display.reviewMessage(line),
               !unidentified || line.uncertainWords || reviewOnly {
                Text(reason)
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(important ? warning : muted)
                    .padding(.bottom, 7)
            } else if reviewOnly && important && !line.voiceUnclear {
                Text("Linked to a note that needs review")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(muted)
                    .padding(.bottom, 7)
            }
            Button {
                guard let meeting = model.meetingID else { return }
                followsInitialResults = false
                editing = EditRequest(meeting: meeting, target: .phrase(line.id), initial: line.text,
                                      confirmsWording: line.uncertainWords)
            } label: {
                Text(line.text)
                    .font(.body.weight(.regular))
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(line.uncertainWords ? "Confirm or edit these words." : "Edit this turn.")
            if model.editedRows.contains(index + 1), let original = model.originalLine(index) {
                OriginalTurn(voice: Display.speaker(original.person, among: labels, aliases: [:]),
                             words: original.text)
            }
        }
    }

    private func rename(_ id: String) {
        guard let meeting = model.meetingID else { return }
        followsInitialResults = false
        editing = EditRequest(meeting: meeting, target: .name(id), initial: model.aliases[id] ?? "")
    }
}

/// Measure the actual text height. Assign each subsequent meeting to the
/// shorter column, retaining source order for VoiceOver and narrow layouts.
private struct HistoryColumns: Layout {
    private func frames(_ proposal: ProposedViewSize, _ subviews: Subviews) -> [CGRect] {
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 360
        let column = MeetingPresentation.columnWidth(width)
        let proposal = ProposedViewSize(width: column, height: nil)
        let heights = subviews.map { $0.sizeThatFits(proposal).height }
        return MeetingPresentation.cards(width: width, heights: heights)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let items = frames(proposal, subviews)
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 360
        return CGSize(width: width, height: items.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = frames(ProposedViewSize(width: bounds.width, height: nil), subviews)
        for (view, frame) in zip(subviews, frames) {
            view.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(frame.size))
        }
    }
}

/// A single ink stroke next to the timer. Its thickness follows microphone
/// level. With no signal or Reduce Motion, the time-driven animation pauses.
private struct InkLevel: View {
    let level: Float
    let still: Bool

    var body: some View {
        let amount = MeetingPresentation.inkLevel(level)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still || amount < 0.02)) { tick in
            let phase = still ? 0 : tick.date.timeIntervalSinceReferenceDate * 3.7
            InkStroke(amount: still ? 0 : amount, phase: phase)
                .fill(Color(white: still ? Double(0.68 + amount * 0.25) : 0.88))
                .animation(still ? nil : .easeInOut(duration: 0.15), value: amount)
        }
        .frame(width: 43, height: 22)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int(min(1, max(0, level)) * 100)) percent")
    }

    private struct InkStroke: Shape {
        var amount: CGFloat
        let phase: Double
        var animatableData: CGFloat {
            get { amount }
            set { amount = newValue }
        }
        func path(in rect: CGRect) -> Path {
            var path = Path()
            let crest = CGFloat(0.5 + 0.23 * sin(phase))
            let variation = CGFloat(0.6 + 0.4 * cos(phase * 1.3))
            func point(_ step: Int, _ side: CGFloat) -> CGPoint {
                let x = CGFloat(step) / 42
                let taper = sin(.pi * x)
                let away = (x - crest) * 5
                let pressure = 0.28 + 0.72 / (1 + away * away)
                let offset = sin(x * 5.3 + CGFloat(phase)) * 2.5 * amount
                let thickness = 1.3 + amount * (5 + 2 * variation) * pressure
                return CGPoint(x: rect.minX + x * rect.width, y: rect.midY + taper * (offset + side * thickness))
            }
            path.move(to: point(0, 1))
            for i in 1...42 { path.addLine(to: point(i, 1)) }
            for i in (0..<42).reversed() { path.addLine(to: point(i, -1)) }
            path.closeSubpath()
            return path
        }
    }
}

/// Each incoming snapshot is rendered as one text layout. Keep the shared
/// prefix and suffix fixed while only the changed glyph runs settle into place.
private struct StreamingWords: View {
    let words: String
    let still: Bool
    @State private var change = MeetingPresentation.Caption(previous: "", current: "")
    @State private var progress = 1.0

    var body: some View {
        let updated = Text(verbatim: change.incoming).customAttribute(Incoming())
        Group {
            if words.isEmpty {
                Text("Listening…")
            } else if still {
                Text(verbatim: words)
            } else {
                Text("\(Text(verbatim: change.before))\(updated)\(Text(verbatim: change.after))")
                    .textRenderer(Reveal(progress: progress))
            }
        }
        .onChange(of: words, initial: true) { old, current in
            change = .init(previous: old, current: current)
            progress = still || change.incoming.isEmpty ? 1 : 0
        }
        .task(id: words) {
            guard !still, !words.isEmpty else { return }
            await Task.yield()
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.22)) { progress = 1 }
        }
    }

    private struct Incoming: TextAttribute {}
    private struct Reveal: TextRenderer {
        var progress: Double
        var animatableData: Double {
            get { progress }
            set { progress = newValue }
        }
        func draw(layout: Text.Layout, in context: inout GraphicsContext) {
            for line in layout {
                for run in line {
                    var pen = context
                    if run[Incoming.self] != nil {
                        pen.opacity *= 0.46 + progress * 0.54
                        pen.translateBy(x: 0, y: CGFloat(1 - progress) * 3)
                    }
                    pen.draw(run)
                }
            }
        }
    }
}

private struct OriginalTurn: View {
    let voice: String
    let words: String
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(expanded ? "Hide original" : "Edited · Show original") { expanded.toggle() }
                .font(.footnote.weight(.medium))
                .frame(minHeight: 44)
            if expanded {
                Text(voice).font(.footnote.weight(.semibold))
                Text(words).font(.subheadline).lineSpacing(3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(Color(white: 0.69))
    }
}

private struct TurnSelection: Identifiable {
    let id = UUID()
    let meeting: UUID
    let turn: String
}

/// One tap identifies exactly one turn. Rename has a separate, visibly
/// meeting-wide scope, and never changes the source speaker or a task owner.
private struct SpeakerPicker: View {
    @ObservedObject var model: MeetingProduct
    let selection: TurnSelection
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var renaming: String?
    @State private var alias = ""
    @FocusState private var focused: Bool

    private var location: Int? {
        guard model.phase == .done, model.meetingID == selection.meeting else { return nil }
        return model.lines.firstIndex { $0.id == selection.turn }
    }

    private func label(_ id: String) -> String {
        MeetingPresentation.speaker(id, among: model.speakerIDs, aliases: model.aliases)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(renaming == nil ? "Who said this?" : "Rename this speaker")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: .circle)
                .accessibilityLabel("Cancel")
            }
            if let index = location {
                let line = model.lines[index]
                if let id = renaming {
                    renameForm(id)
                } else {
                    Text(line.text).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(model.speakerIDs + ["?"], id: \.self) { id in
                                choice(id, current: line)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                }
            }
        }
        .padding(.horizontal, 22).padding(.top, 21)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .presentationDetents(typeSize.isAccessibilitySize ? [.medium, .large] :
            [.height(min(480, 195 + 55 * CGFloat(model.speakerIDs.count)))])
        .presentationDragIndicator(.visible)
    }

    private func choice(_ id: String, current line: ReviewLine) -> some View {
        HStack(spacing: 10) {
            Button {
                if let index = location { model.relabel(index, as: id) }
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    Text(label(id)).font(.body.weight(.medium))
                    if id == line.person {
                        Image(systemName: "checkmark").font(.footnote.weight(.semibold))
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(id == line.person ? .isSelected : [])
            .accessibilityHint("Apply to this turn only.")
            if id != "?" && model.lines.contains(where: { $0.person == id }) {
                Button("Rename") {
                    alias = model.aliases[id] ?? ""
                    renaming = id
                    focused = true
                }
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .accessibilityLabel("Rename \(label(id)) throughout this meeting")
            }
        }
    }

    private func renameForm(_ id: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                TextField(label(id), text: $alias)
                    .focused($focused)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .padding(14)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 15))
                    .submitLabel(.done)
                    .onSubmit { saveAlias(id) }
                Text("This name applies to every turn by \(label(id)) in this meeting.")
                    .font(.subheadline).foregroundStyle(.secondary)
                HStack {
                    Button("Back") { renaming = nil }.frame(minHeight: 44)
                    Spacer()
                    Button("Save") { saveAlias(id) }
                        .font(.headline)
                        .disabled(alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .frame(minHeight: 44)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    private func saveAlias(_ id: String) {
        guard location != nil, !alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        model.rename(id, to: alias)
        dismiss()
    }
}

private struct EditRequest: Identifiable {
    enum Target {
        case name(String), phrase(String)
    }
    let id = UUID()
    let meeting: UUID
    let target: Target
    let initial: String
    var confirmsWording = false
}

private struct MeetingEditor: View {
    let request: EditRequest
    let save: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft: String
    @FocusState private var focused: Bool

    init(request: EditRequest, save: @escaping (String) -> Void) {
        self.request = request
        self.save = save
        _draft = State(initialValue: request.initial)
    }

    private var clean: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var title: String {
        switch request.target {
        case .name: return "Rename this speaker"
        case .phrase: return "Edit transcript"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch request.target {
                case .name:
                    Section {
                        TextField("Name", text: $draft)
                            .textContentType(.name)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { commit() }
                    } footer: {
                        Text("This changes only this speaker’s name throughout the current meeting.")
                    }
                case .phrase:
                    Section {
                        TextField("Spoken words", text: $draft, axis: .vertical)
                            .lineLimit(3...12)
                            .focused($focused)
                    } footer: {
                        Text(request.confirmsWording
                             ? "If you heard these words, tap Confirm. Otherwise correct them or cancel to keep the warning."
                             : "Only this line changes. Check the notes after saving.")
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.confirmsWording && clean == request.initial ? "Confirm" : "Save") {
                        commit()
                    }.disabled(clean.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func commit() {
        guard !clean.isEmpty else { return }
        if request.confirmsWording || clean != request.initial { save(clean) }
        dismiss()
    }
}

#endif
