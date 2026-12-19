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

    static func meterHeight(_ level: Float, index: Int) -> CGFloat {
        let gain = max(0, min(1, CGFloat(level.isFinite ? level : 0) * 3.8))
        let ranges: [CGFloat] = [10, 20, 15, 8]
        return 5 + gain * ranges[index]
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
    @State private var evidenceIDs: [String] = []
    @State private var transcriptShown = false
    @State private var followsInitialResults = false
    @State private var returnToNote: Int?
    @State private var pendingDeletion: MeetingListItem?
    @State private var watchingDraft = true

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
                watchingDraft = true
            }
        }
        .onChange(of: model.notesPanel) { _, next in
            guard next != nil, results else { return }
            if page == .summary {
                displayed("notes")
            } else if followsInitialResults && transcriptShown && editing == nil {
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
                    TextField("Search meetings", text: $query)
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
                            Divider()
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

    private func searchRow(_ hit: MeetingSearchHit) -> some View {
        Button {
            searching = false
            model.open(hit)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text("\(filterLabel(hit.kind))  ·  \(shortDate(hit.meeting.date))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(muted)
                Text(hit.title).font(.headline).lineLimit(roomy ? nil : 2)
                if !hit.detail.isEmpty {
                    Text(hit.detail).font(.subheadline).lineLimit(roomy ? nil : 3).foregroundStyle(muted)
                }
                if hit.kind != .meetings && hit.title != title(hit.meeting) && hit.detail != title(hit.meeting) {
                    Text(title(hit.meeting)).font(.caption).foregroundStyle(muted).lineLimit(1)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(hit.turnIDs.isEmpty ? "Open meeting." : "Open the matching transcript turns.")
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
                                    VStack(alignment: .leading, spacing: 5) {
                                        Text(shortDate(group.meeting.date))
                                            .font(.caption.weight(.semibold)).foregroundStyle(muted)
                                        HStack {
                                            Text(title(group.meeting)).font(.title3.bold()).tracking(-0.35)
                                            Spacer()
                                            Image(systemName: "chevron.right")
                                                .font(.footnote.weight(.semibold)).foregroundStyle(muted)
                                        }
                                    }
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(.isHeader)
                                .padding(.bottom, 6)
                                ForEach(group.actions) { action in
                                    if let task = action.entry {
                                        Divider()
                                        taskRow(task, responsible: action.ownerName,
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
            HStack(alignment: .firstTextBaseline) {
                Text("Live transcript").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 12)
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
                    VStack(alignment: .leading, spacing: 16) {
                        Text(model.draft.isEmpty ? "Listening…" : model.draft)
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
                .onChange(of: model.draft, initial: true) { _, words in
                    guard !words.isEmpty else { return }
                    model.viewUpdated("draft")
                    if watchingDraft { proxy.scrollTo("draft-end", anchor: .bottom) }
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
            VStack(spacing: 20) {
                if model.usesLegacyCount && model.seconds >= 330 {
                    Text("Recording stops at 06:00").font(.footnote.weight(.medium)).foregroundStyle(warning)
                }
                PearlMeter(level: model.meter, still: reduceMotion)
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

    @ViewBuilder
    private var reviewBanner: some View {
        let count = flagged.count
        if count > 0 && !reviewOnly && evidenceIDs.isEmpty {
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
                .foregroundStyle(warning)
                .padding(.horizontal, 14)
                .frame(minHeight: 46)
                .background(warning.opacity(0.085), in: RoundedRectangle(cornerRadius: 15))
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

    @ViewBuilder
    private func noteSections(_ summary: MeetingSummary) -> some View {
        let groups = Dictionary(grouping: summary.items.indices) { i in
            Display.group(summary.items[i], in: model.lines, speakerIDs: labels, partial: model.isPartial)
        }
        let overview = Display.sources(summary.citedRows ?? [], in: model.lines)
        let uncertain = Set((groups[.review] ?? []).flatMap { summary.items[$0].evidence })
        let tentative = overview.contains { uncertain.contains($0) || Display.reviewMessage(model.lines[$0 - 1]) != nil }
        let order: [Group] = page == .tasks ? [.actions, .open, .review] : Group.allCases
        if page == .summary && !tentative && !overview.isEmpty {
            summaryText(summary, ids: overview)
        }
        if page == .tasks && (groups[.actions] ?? []).isEmpty && (groups[.open] ?? []).isEmpty {
            Text("No confirmed tasks.").font(.body).foregroundStyle(muted)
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
                            taskRow(note, responsible: owner(note),
                                    link: sourceLabel(ids)) {
                                showSources(ids, from: index)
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

    private func taskRow(_ note: SummaryEntry, responsible: String?,
                         link: String, open: @escaping () -> Void) -> some View {
        let metadata = Display.taskInfo(note, owner: responsible)
        return VStack(alignment: .leading, spacing: 2) {
            Button(action: open) {
                VStack(alignment: .leading, spacing: 7) {
                    Text(note.text)
                        .font(.body).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if !metadata.isEmpty {
                        Text(metadata)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(note.dateNeedsReview == true ? warning : Color(white: 0.8))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(link)
            .accessibilityHint("Open all supporting turns.")
            HStack(alignment: .center, spacing: 4) {
                Button(action: open) {
                    sourceLink(link).frame(minHeight: 44, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                Spacer(minLength: 3)
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 3)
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
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 15) {
                if model.isPartial {
                    ForEach(Array(model.gaps.enumerated()), id: \.offset) { _, gap in
                        Text(gap).font(.subheadline.weight(.medium)).foregroundStyle(warning)
                    }
                }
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
                if rows.isEmpty {
                    Text(reviewOnly ? "No more turns need review." : "No matching turns.")
                        .foregroundStyle(muted)
                }
                ForEach(rows, id: \.self) { index in
                    if model.lines.indices.contains(index) {
                        transcriptTurn(model.lines[index], at: index)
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

    private func transcriptTurn(_ line: ReviewLine, at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                speakerMenu(line)
                Spacer(minLength: 4)
                Text(stamp(line))
                    .font(.footnote.weight(.medium)).monospacedDigit()
                    .foregroundStyle(muted)
                    .multilineTextAlignment(.trailing)
                    .layoutPriority(1)
            }
            if let reason = Display.reviewMessage(line) {
                Label(reason, systemImage: "exclamationmark.circle")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(warning)
                    .padding(.bottom, 7)
            } else if reviewOnly {
                Text("Linked to a note that needs review")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(warning)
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
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(Display.speaker(original.person, among: labels, aliases: [:]))
                            .font(.footnote.weight(.semibold))
                        Text(original.text).font(.subheadline).lineSpacing(3)
                    }
                    .foregroundStyle(muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, 6)
                } label: {
                    Text("Edited · Original turn")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(muted)
                        .frame(minHeight: 44)
                }
            }
        }
    }

    private func speakerMenu(_ line: ReviewLine) -> some View {
        let meeting = model.meetingID
        return Menu {
            Section("Change this turn") {
                ForEach(labels + ["?"], id: \.self) { speaker in
                    Button {
                        guard meeting == model.meetingID,
                              let index = model.lines.firstIndex(where: { $0.id == line.id }) else { return }
                        returnToNote = nil
                        followsInitialResults = false
                        model.relabel(index, as: speaker)
                    } label: {
                        if line.person == speaker && !line.voiceUnclear {
                            Label(name(speaker), systemImage: "checkmark")
                        } else {
                            Text(name(speaker))
                        }
                    }
                }
            }
            if labels.contains(line.person) {
                Button("Rename this speaker", systemImage: "pencil") { rename(line.person) }
            }
        } label: {
            HStack(spacing: 6) {
                Text(name(line.person)).font(.subheadline.weight(.semibold))
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .multilineTextAlignment(.leading)
            .foregroundStyle(muted)
            .frame(minHeight: 44, alignment: .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(TapGesture().onEnded { followsInitialResults = false })
        .accessibilityLabel("Change this turn. Currently \(name(line.person))")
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

/// Four quiet marks follow actual input. Silence and Reduce Motion never animate.
private struct PearlMeter: View {
    let level: Float
    let still: Bool
    var body: some View {
        Group {
            if still {
                Image(systemName: "mic.fill").font(.title3)
            } else {
                HStack(spacing: 4) {
                    ForEach(0..<4, id: \.self) { i in
                        Capsule()
                            .frame(width: 5, height: MeetingPresentation.meterHeight(level, index: i))
                    }
                }
                .animation(.easeOut(duration: 0.11), value: level)
            }
        }
        .foregroundStyle(Color(white: 0.89))
        .frame(height: 30)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int(min(1, max(0, level)) * 100)) percent")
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
