#if os(iOS)
import SwiftUI
import UIKit

/// Select evidence before writing. Browsing or searching never creates a task.
@MainActor
struct TranscriptPicker: View {
    let model: MeetingProduct
    let source: MeetingProduct.TranscriptSources
    struct Change {
        let originalID: String
        let choose: (MeetingSearchHit) -> Bool
    }
    let openLine: (Int) -> Void
    let change: Change?
    @State private var positioned = false

    init(model:MeetingProduct, source:MeetingProduct.TranscriptSources, change:Change? = nil,
         openLine:@escaping (Int) -> Void) {
        self.model = model
        self.source = source
        self.change = change
        self.openLine = openLine
    }
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var result: (query:String,rows:[MeetingProduct.TranscriptSources.Match])?
    @State private var selected: PersonalTaskDraft?
    @State private var stale = false

    var body: some View {
        if let selected {
            PersonalTaskEditor(model:model,draft:selected)
        } else {
            NavigationStack {
                Group {
                    if let result {
                        if result.rows.isEmpty {
                            ContentUnavailableView.search(text:query)
                        } else {
                            ScrollViewReader { position in
                                List(result.rows) { row in
                                    let hit = source.index.documents[row.id].hit
                                    Button {
                                        guard result.query == query else { return }
                                        if let change {
                                            guard change.choose(hit) else { stale = true; return }
                                            dismiss()
                                            return
                                        }
                                        switch source.purpose {
                                        case .find:
                                            guard let row = model.currentTranscriptRow(hit) else { stale = true; return }
                                            openLine(row)
                                            dismiss()
                                        case .task:
                                            guard let draft = model.personalDraft(hit) else { stale = true; return }
                                            selected = draft
                                        }
                                    } label: {
                                        VStack(alignment:.leading,spacing:6) {
                                            HStack(alignment:.firstTextBaseline,spacing:12) {
                                                if hit.id == change?.originalID {
                                                    Image(systemName:"checkmark.circle.fill")
                                                        .accessibilityLabel("Current quote")
                                                }
                                                Text(verbatim:hit.detail)
                                                Spacer(minLength:0)
                                                if let time = row.start {
                                                    Text(MeetingPresentation.clock(time))
                                                        .monospacedDigit().layoutPriority(1)
                                                }
                                            }
                                            .font(.subheadline.weight(.medium)).foregroundStyle(Color(white:0.69))
                                            Text(verbatim:hit.title)
                                                .font(.body).lineSpacing(3)
                                                .fixedSize(horizontal:false,vertical:true)
                                        }
                                        .multilineTextAlignment(.leading)
                                        .padding(.vertical,9)
                                        .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityHint(change != nil ? "Use this line instead and return to your draft." :
                                        (source.purpose == .task ? "Open a blank task linked to this line." :
                                            "Open this part of the transcript."))
                                }
                                .listStyle(.plain)
                                .scrollDismissesKeyboard(.immediately)
                                .onAppear {
                                    guard let change, result.query.isEmpty, !positioned,
                                          let row = result.rows.first(where:{
                                              source.index.documents[$0.id].hit.id == change.originalID
                                          }) else { return }
                                    positioned = true
                                    position.scrollTo(row.id,anchor:.center)
                                }
                            }
                        }
                    } else {
                        ProgressView().accessibilityLabel("Finding transcript lines")
                    }
                }
                .navigationTitle(change != nil ? "Change line" :
                                    (source.purpose == .task ? "Choose a line" : "Find in transcript"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarBackground(Color(uiColor:.systemBackground), for:.navigationBar)
                .toolbarBackground(.visible, for:.navigationBar)
                .searchable(text:$query,placement:.navigationBarDrawer(displayMode:.always),
                            prompt:"Search words or speakers")
                .toolbar {
                    ToolbarItem(placement:.cancellationAction) { Button("Cancel") { dismiss() } }
                }
                .alert("This line has changed",isPresented:$stale) {
                    Button("Close") { dismiss() }
                } message: { Text("Open the updated meeting to choose a line.") }
                .task(id:query) {
                    let needle = query
                    if !needle.isEmpty, source.index.documents.count > 300 {
                        try? await Task.sleep(for:.milliseconds(75))
                    }
                    guard !Task.isCancelled else { return }
                    let source = source
                    let search = Task.detached(priority:.userInitiated) { try source.matching(needle) }
                    let rows = await withTaskCancellationHandler {
                        try? await search.value
                    } onCancel: { search.cancel() }
                    guard !Task.isCancelled, needle == query, let rows else { return }
                    result = (needle, rows)
                }
            }
            .preferredColorScheme(.dark)
            .tint(.white)
        }
    }
}

/// A separate, explicitly written follow-up. The excerpt stays a source link
/// and never enters the title field or either system editor automatically.
@MainActor
struct PersonalTaskEditor: View {
    let model: MeetingProduct
    @State private var draft: PersonalTaskDraft
    @State private var changing: MeetingProduct.TranscriptSources?
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var date: Date
    @State private var scheduled: Bool
    @State private var timed: Bool
    @State private var saving = false
    @State private var failed = false
    @State private var confirmRemoval = false
    @State private var destinationOpen = false
    @FocusState private var writing: Bool

    init(model: MeetingProduct, draft: PersonalTaskDraft) {
        self.model = model
        _draft = State(initialValue:draft)
        _title = State(initialValue:draft.title)
        _scheduled = State(initialValue:draft.due != nil)
        _timed = State(initialValue:draft.includeTime)
        // The initial value is a suggestion only after a deliberate toggle.
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = draft.zone
        let next = calendar.nextDate(after:Date(),matching:DateComponents(minute:0,second:0),
                                     matchingPolicy:.nextTime) ?? Date()
        _date = State(initialValue:draft.due ?? next)
    }

    private var clean: String? { ReviewRecord.PersonalTask.cleanTitle(title) }
    private var keepingClock: Bool {
        scheduled && timed && draft.keepsSavedClock(date)
    }
    private var ambiguousTime: Bool {
        scheduled && timed && BetaTaskFlow.Schedule.timed.components(for:date,zone:draft.zone) == nil
    }
    private var duplicate: Bool {
        guard let clean else { return false }
        return draft.otherTitles.contains { $0.caseInsensitiveCompare(clean) == .orderedSame }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What will you do?",text:$title,axis:.vertical)
                        .lineLimit(1...5).font(.body.weight(.medium))
                        .focused($writing).textInputAutocapitalization(.sentences)
                        .accessibilityLabel("Task title")
                } footer: {
                    if duplicate {
                        Text("You already have a task with this title from these lines.")
                    } else if !title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && clean == nil {
                        Text("Use a short title of up to 120 characters.")
                    } else if !draft.isEditing {
                        Text("Adds to My tasks without changing the transcript.")
                    }
                }

                Section {
                    Toggle(isOn:$scheduled) {
                        Label("Due date",systemImage:"calendar")
                    }.tint(Color(white:0.6))
                    if scheduled {
                        DatePicker("Date",selection:$date,displayedComponents:.date)
                        Toggle(isOn:$timed) {
                            Label("Time",systemImage:"clock")
                        }.tint(Color(white:0.6))
                        if timed {
                            DatePicker("Due at",selection:$date,displayedComponents:.hourAndMinute)
                        }
                    }
                } footer: {
                    if keepingClock {
                        Text("Editing the title keeps the original time. Choose a different time to reschedule.")
                    } else if ambiguousTime {
                        Text("This time is unclear when the clocks change. Pick a different time or turn off Time.")
                    } else if scheduled && draft.zone.identifier != TimeZone.current.identifier {
                        Text("Dates use the meeting’s time zone (\(draft.zone.identifier)).")
                    }
                }
                .environment(\.timeZone,draft.zone)

                Section("From the transcript") {
                    ForEach(draft.quotes) { quote in
                        VStack(alignment:.leading,spacing:6) {
                            HStack(alignment:.firstTextBaseline,spacing:10) {
                                Text(verbatim:quote.speaker).fixedSize(horizontal:false,vertical:true)
                                Spacer(minLength:0)
                                if let at = quote.start {
                                    Text(MeetingPresentation.clock(at)).monospacedDigit().layoutPriority(1)
                                }
                            }
                            .font(.footnote.weight(.medium)).foregroundStyle(.secondary)
                            Text(verbatim:quote.text)
                                .font(.subheadline).lineSpacing(3)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        .padding(.vertical,4)
                        .accessibilityElement(children:.combine)
                    }
                    if draft.sourceID != nil {
                        Button {
                            writing = false
                            if let source = model.changeSource(for:draft) { changing = source }
                            else { failed = true }
                        } label: {
                            Label("View or change line",systemImage:"text.quote")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth:.infinity,alignment:.leading)
                                .contentShape(Rectangle())
                        }
                        .accessibilityHint("Read nearby lines. Choosing another line keeps your title and date.")
                    }
                }
                if draft.isEditing {
                    Section {
                        Button("Delete task",role:.destructive) { confirmRemoval = true }
                            .confirmationDialog("Delete this task?",isPresented:$confirmRemoval,titleVisibility:.visible) {
                                Button("Delete task",role:.destructive) { commit(remove:true) }
                                Button("Cancel",role:.cancel) {}
                            } message: { Text("Your transcript will stay in Ledger.") }
                    } footer: {
                        Text("Edits here won’t change calendar events or reminders you already saved.")
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(saving)
            .navigationTitle(draft.isEditing ? "Edit task" : "New task")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement:.confirmationAction) {
                    if saving { ProgressView() }
                    else {
                        Button("Save") { commit(remove:false) }
                            .disabled(clean == nil || duplicate || (ambiguousTime && !keepingClock))
                    }
                }
            }
            .sheet(item:$changing) { source in
                if let originalID = draft.sourceID {
                    TranscriptPicker(model:model,source:source,change:.init(originalID:originalID) { hit in
                        guard !saving, let replacement = model.changingSource(of:draft,to:hit) else { return false }
                        draft = replacement
                        return true
                    },openLine:{ _ in })
                }
            }
            .alert("This task is open in another editor",isPresented:$destinationOpen) {
                Button("OK",role:.cancel) {}
            } message: {
                Text("Finish editing the event, reminder or task in the other window first.")
            }
            .alert("Couldn’t save this change",isPresented:$failed) {
                Button("OK",role:.cancel) {}
            } message: {
                Text("Check that the phone is unlocked. If the meeting changed, reopen it and try again.")
            }
        }
        .onChange(of:scheduled) { _,_ in writing = false }
        .interactiveDismissDisabled(saving)
        .preferredColorScheme(.dark)
        .tint(.white)
    }

    private func commit(remove:Bool) {
        guard !saving else { return }
        let receipts = BetaActionReceipts.shared
        let key = BetaActionReceipts.Key(meetingID:draft.meetingID,personalID:draft.id)
        guard receipts.beginEdit(key) else {
            destinationOpen = true
            return
        }
        writing = false
        saving = true
        Task {
            defer { receipts.endEdit(key) }
            let ok: Bool
            if remove {
                ok = await model.removePersonalTask(draft)
            } else {
                ok = await model.savePersonalTask(draft,title:title,due:scheduled ? date : nil,includeTime:timed)
            }
            saving = false
            if ok { dismiss() } else { failed = true }
        }
    }
}

/// A source link, a local completion checkbox, and the native editors are
/// independent targets. A task tap never changes its state.
@MainActor
struct BetaTaskRow: View {
    let model: MeetingProduct
    @State private var editing: PersonalTaskDraft?
    let hit: MeetingSearchHit
    let note: SummaryEntry
    let stacked: Bool
    var now = Date()
    let open: () -> Void
    @Environment(\.locale) private var locale
    @ObservedObject private var tasks = BetaTaskState.shared
    private let muted = Color(white:0.69)
    @State private var statusFailed = false

    var body: some View {
        let state = tasks.state(note:note,meeting:hit.meeting)
        let done = state.status == "done"
        let due = BetaTaskDeadline(hit:hit,now:now,locale:locale)
        let owner = hit.ownerName ?? "Unassigned"
        let actions = stacked ? AnyLayout(VStackLayout(alignment:.leading,spacing:2)) :
            AnyLayout(HStackLayout(alignment:.center,spacing:8))
        HStack(alignment:.top,spacing:5) {
            BetaTaskCheck(note:note,meeting:hit.meeting) { model.taskIsCurrent(hit) }
            VStack(alignment:.leading,spacing:3) {
                Button(action:open) {
                    HStack(alignment:.firstTextBaseline,spacing:9) {
                        Text(due.title)
                            .font(.headline.weight(.semibold)).tracking(-0.25).lineSpacing(2)
                            .strikethrough(done)
                            .foregroundStyle(done ? muted : Color(white:0.956))
                            .fixedSize(horizontal:false,vertical:true)
                            .frame(maxWidth:.infinity,alignment:.leading)
                        Image(systemName:"arrow.up.right")
                            .font(.caption2.weight(.semibold)).foregroundStyle(muted)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight:44,alignment:.leading)
                    .multilineTextAlignment(.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Read the supporting transcript turns.")
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:10) { metadata(owner,due,done) }.fixedSize()
                    VStack(alignment:.leading,spacing:4) { metadata(owner,due,done) }
                        .fixedSize(horizontal:false,vertical:true)
                }
                actions {
                    Menu {
                        BetaTaskStatusChoices(status:state.status) { next in
                            statusFailed = !model.taskIsCurrent(hit) || !tasks.setStatus(
                                next,note:note,meeting:hit.meeting,expectedVersion:state.version)
                        }
                    } label: {
                        HStack(spacing:5) {
                            Text(BetaExchange.statuses[state.status] ?? "Unavailable")
                                .font(.subheadline.weight(.medium))
                            Image(systemName:"chevron.down").font(.caption2.weight(.semibold))
                        }
                        .foregroundStyle(done ? muted : Color.white.opacity(0.9))
                        .frame(minWidth:44,minHeight:44,alignment:.leading).contentShape(Rectangle())
                    }
                    .disabled(state.status == "unavailable")
                    .accessibilityLabel("Status of \(due.title)")
                    .accessibilityValue(BetaExchange.statuses[state.status] ?? "Unavailable")
                    .accessibilityHint("Choose open, in progress, or done.")
                    if !stacked { Spacer(minLength:0) }
                    HStack(spacing:4) {
                        if note.personalID != nil {
                            Button {
                                editing = model.personalDraft(hit)
                                if editing == nil { statusFailed = true }
                            } label: {
                                Image(systemName:"pencil").font(.body.weight(.semibold))
                                    .frame(width:36,height:36).background(.white.opacity(0.075),in:Circle())
                                    .frame(width:44,height:44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Edit task, \(note.text)")
                        }
                        BetaActionMenu(note:note,meeting:hit.meeting) { model.taskIsCurrent(hit) }
                    }
                }.padding(.top,3)
            }
        }
        .padding(.leading,-9)
        .padding(.top,4).padding(.bottom,6)
        .sheet(item:$editing) { draft in PersonalTaskEditor(model:model,draft:draft) }
        .alert("Couldn’t update the task",isPresented:$statusFailed) {
            Button("OK",role:.cancel) {}
        } message: { Text("Check its latest status, then try again with the phone unlocked.") }
    }

    @ViewBuilder private func metadata(_ owner:String, _ due:BetaTaskDeadline, _ done:Bool) -> some View {
        Text(owner).font(.subheadline.weight(.medium)).foregroundStyle(muted)
            .accessibilityLabel("Owner, \(owner)")
        if due.window != .undated || !(note.due?.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty ?? true) {
            let late = due.late && !done
            let label = late ? "Overdue · " + due.label : due.label
            Label(label,systemImage:late ? "exclamationmark.circle" : "clock")
                .font(.caption.weight(late ? .semibold : .medium)).monospacedDigit()
                .foregroundStyle(late ? Color.white : muted)
                .accessibilityLabel(late ? label : "Due, \(label)")
        }
    }
}

@MainActor
struct BetaInboxView: View {
    @ObservedObject var model: MeetingProduct
    let close: () -> Void
    @ObservedObject private var tasks = BetaTaskState.shared
    @Environment(\.dynamicTypeSize) private var size
    @Binding private var filter: BetaTaskState.Filter
    @AppStorage("buddy.actions.byDate") private var byDate = false
    @Binding private var query: String
    @State private var searching = false
    @FocusState private var searchActive: Bool
    private let muted = Color(white:0.69)
    private let pearl = Color(white:0.956)

    init(model: MeetingProduct, filter: Binding<BetaTaskState.Filter>, query: Binding<String>,
         close: @escaping () -> Void) {
        self.model = model
        self._filter = filter
        self._query = query
        self._searching = State(initialValue: !query.wrappedValue.isEmpty)
        self.close = close
    }

    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scene
    @State private var inbox = BetaTaskState.Inbox()
    @State private var loadedRevision: Int?

    private struct Revision: Equatable {
        let library: Int
        let ledger: Int
    }

    private func refresh() {
        inbox = tasks.inbox(model.localActionGroups,suggestions:model.suggestedGroups)
        loadedRevision = model.libraryChange
    }

    var body: some View {
        let visible = inbox.sections(filter:filter,byDate:byDate,query:query,locale:locale)
        let hasQuery = !query.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
        let loading = loadedRevision != model.libraryChange || model.loadingHistory
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:10) {
                Button(action:close) {
                    Image(systemName:"chevron.left").font(.headline)
                        .frame(width:44,height:44).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(),in:.circle)
                .accessibilityLabel("Back to meetings")
                Text("Actions").font(.title.bold()).tracking(-0.65)
                    .lineLimit(1).minimumScaleFactor(0.72)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength:2)
                Button {
                    searching.toggle()
                    if !searching { query = ""; searchActive = false }
                } label: {
                    Image(systemName:searching ? "xmark" : "magnifyingglass")
                        .frame(width:44,height:44).contentShape(Circle())
                }.accessibilityLabel(searching ? "Close search" : "Search actions")
                Menu {
                    Picker("Group actions",selection:$byDate) {
                        Label("By meeting",systemImage:"rectangle.stack").tag(false)
                        Label("By deadline",systemImage:"calendar").tag(true)
                    }
                } label: {
                    Image(systemName:"arrow.up.arrow.down").font(.subheadline.weight(.semibold))
                        .frame(width:44,height:44).contentShape(Circle())
                }
                .glassEffect(.regular.interactive(),in:.circle)
                .accessibilityLabel("Group actions by meeting or deadline")
                .accessibilityValue(byDate ? "Grouped by deadline" : "Grouped by meeting")
            }
            .padding(.horizontal,18).padding(.top,14)
            if searching {
                TextField("Task, meeting, person or date",text:$query)
                    .focused($searchActive).onAppear { searchActive = query.isEmpty }
                    .submitLabel(.search).onSubmit { searchActive = false }
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .padding(.horizontal,15).frame(minHeight:44)
                    .background(.thinMaterial,in:Capsule()).padding(.horizontal,18)
            } else if !loading && !model.incompleteHistory {
                counts
            }
            if model.loadingHistory && !visible.isEmpty {
                MeetingLibraryProgress(older:model.loadingOlderMeetings)
            }
            Group {
                if size.isAccessibilitySize {
                    Menu {
                        filters
                    } label: {
                        Label("Filter · \(filter.rawValue)",systemImage:"line.3.horizontal.decrease")
                            .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
                    }
                } else {
                    filters.pickerStyle(.segmented)
                }
            }
            .padding(.horizontal,20).padding(.vertical,4)
            if loading && visible.isEmpty {
                ProgressView(model.loadingOlderMeetings ? "Checking older meetings…" : "Opening actions…")
                    .font(.subheadline).foregroundStyle(muted)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            } else if visible.isEmpty && model.incompleteHistory {
                ContentUnavailableView("No matching actions",systemImage:"checklist",
                    description:Text("Some saved meetings couldn’t be checked."))
            } else if visible.isEmpty {
                ContentUnavailableView {
                    Label(hasQuery ? "No matching actions" : filter == .review ? "All caught up" :
                        filter == .done ? "No completed tasks" : (filter == .active ? "No active tasks" : "No tasks yet"),
                          systemImage:hasQuery ? "magnifyingglass" : "checklist")
                } description: {
                    Text(hasQuery ? "Try another name or keyword." :
                         filter == .review ? "Nothing needs your review." :
                         filter == .done ? "Tap the circle beside a task to complete it." :
                         "Follow-ups from your meetings will appear here.")
                }
            } else {
                GeometryReader { geometry in
                    ScrollView {
                        LazyVStack(alignment:.leading,spacing:0) {
                            let stacked = geometry.size.width < 365 || size >= .xxLarge
                            ForEach(visible) { group in section(group,stacked:stacked) }
                        }
                        .padding(.horizontal,21)
                        .padding(.top,6).padding(.bottom,26)
                    }.scrollDismissesKeyboard(.interactively).id(filter.rawValue + String(byDate))
                }
            }
        }
        .frame(maxWidth:720,maxHeight:.infinity)
        .foregroundStyle(pearl).tint(pearl)
        .preferredColorScheme(.dark)
        .onChange(of:Revision(library:model.libraryChange,ledger:tasks.version),initial:true) { _,_ in refresh() }
        .onChange(of:scene) { _,phase in if phase == .active { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.significantTimeChangeNotification)) { _ in
            refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
            if inbox.unavailable > 0 { refresh() }
        }
        .task(id:scene == .active ? inbox.refreshAt : nil) {
            guard scene == .active, let date = inbox.refreshAt else { return }
            do { try await Task.sleep(for:.seconds(max(0,date.timeIntervalSinceNow))) }
            catch { return }
            if !Task.isCancelled { refresh() }
        }
    }

    private var filters: some View {
        Picker("Task filter",selection:$filter) {
            ForEach(BetaTaskState.Filter.allCases,id:\.self) { option in
                Text(option.rawValue).tag(option)
            }
        }
    }

    private var counts: some View {
        let review = inbox.review > 0 ? " · \(inbox.review) to review" : ""
        let unavailable = inbox.unavailable > 0 ? " · \(inbox.unavailable) unavailable" : ""
        return Text("\(inbox.active) active · \(inbox.done) done" + review + unavailable)
            .font(.footnote.weight(.medium)).monospacedDigit().foregroundStyle(muted)
            .fixedSize(horizontal:false,vertical:true)
            .padding(.horizontal,22)
    }

    @ViewBuilder private func row(_ hit:MeetingSearchHit, stacked:Bool) -> some View {
        if let entry = hit.entry {
            if hit.kind == .actions {
                BetaTaskRow(model:model,hit:hit,note:entry,stacked:stacked,now:inbox.now) { model.open(hit) }
            } else {
                SuggestedActionRow(model:model,hit:hit) { model.open(hit) }
            }
        }
    }

    // Let the outer lazy stack materialize individual rows. A deadline bucket
    // can contain hundreds of meetings, even when only two rows fit onscreen.
    private func section(_ group:BetaTaskState.Inbox.Section, stacked:Bool) -> some View {
        Section {
            ForEach(group.rows.enumerated(),id:\.element.id) { index,hit in
                let last = index == group.rows.count - 1
                VStack(alignment:.leading,spacing:0) {
                    Divider()
                    if let source = group.meetingHeader(at:index) {
                        meetingLink(source,compact:true,stacked:stacked)
                    }
                    row(hit,stacked:stacked)
                }
                .padding(.horizontal,16).padding(.bottom,last ? 6 : 0)
                .background(Color(white:0.092),in:UnevenRoundedRectangle(
                    bottomLeadingRadius:last ? 23 : 0,bottomTrailingRadius:last ? 23 : 0))
                .padding(.bottom,last ? 24 : 0)
            }
        } header: {
            Group {
                if let meeting = group.meeting {
                    meetingLink(meeting,compact:false,stacked:stacked).padding(.bottom,9)
                } else if let window = group.window {
                    Text(window.heading).font(.title3.weight(.semibold)).accessibilityAddTraits(.isHeader)
                        .padding(.bottom,10)
                }
            }
            .frame(maxWidth:.infinity,alignment:.leading)
            .padding(.horizontal,16).padding(.top,16)
            .background(Color(white:0.092),in:UnevenRoundedRectangle(topLeadingRadius:23,topTrailingRadius:23))
        }
    }

    private func meetingLink(_ meeting:MeetingListItem, compact:Bool, stacked:Bool) -> some View {
        Button {
            model.open(meeting.id)
        } label: {
            HStack(alignment:.center,spacing:12) {
                VStack(alignment:.leading,spacing:7) {
                    if !compact {
                        Text(meeting.date.formatted(date:.abbreviated,time:.shortened))
                            .font(.caption.weight(.medium)).foregroundStyle(muted)
                    }
                    Text(meeting.title)
                        .font(compact ? .caption.weight(.medium) : .title3.weight(.semibold))
                        .foregroundStyle(compact ? muted : pearl)
                        .tracking(compact ? 0 : -0.35)
                        .multilineTextAlignment(.leading).lineLimit(stacked ? nil : 2)
                }
                Spacer(minLength:0)
                Image(systemName:"chevron.right").font(.caption.weight(.semibold))
                    .foregroundStyle(muted).accessibilityHidden(true)
            }
            .frame(maxWidth:.infinity,minHeight:44,alignment:.leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(compact ? [] : .isHeader)
        .accessibilityHint("Open this meeting.")
    }
}
#endif

#if os(iOS)
@MainActor
struct SuggestedActionRow: View {
    @ObservedObject var model: MeetingProduct
    let hit: MeetingSearchHit
    var compact = false
    var groupedQuestion = false
    let open: () -> Void
    @State private var review: MeetingProduct.ActionReview?
    @State private var preparing: UUID?
    @State private var failed = false
    @State private var openAfterReview: MeetingSearchHit?
    @State private var requestedTask: MeetingSearchHit?
    @State private var personal: PersonalTaskDraft?
    @State private var sourceChanged = false

    private func makeTask() {
        personal = model.personalDraft(hit)
        sourceChanged = personal == nil
    }
    @Environment(\.locale) private var locale
    @Environment(\.dynamicTypeSize) private var size

    @ViewBuilder private func reviewLinks(_ item:MeetingSearchHit) -> some View {
        Button { requestedTask = item; review = nil } label: {
            Label("Make my task",systemImage:"checklist").frame(minHeight:44).contentShape(Rectangle())
        }
        Button { openAfterReview = item; review = nil } label: {
            Text("View transcript").frame(minHeight:44).contentShape(Rectangle())
        }
    }

    private func guidance(_ item:MeetingProduct.ActionReview) -> String {
        if item.excerpts.contains(where:\.voiceUnclear) { return "Check who spoke in the transcript." }
        if BetaTaskFlow.needsDateReview(item.hit.entry,meeting:item.hit.meeting) {
            return "Check the deadline in the transcript. No date has been set."
        }
        if item.hit.entry?.owner == nil && item.hit.entry?.namedOwner == nil {
            return "No owner is confirmed. Check the conversation for a commitment."
        }
        return "Check the wording and speaker in the transcript."
    }

    var body: some View {
        let kind = BetaTaskFlow.ReviewKind(hit.entry)
        let layout = size.isAccessibilitySize && kind == .candidate ? AnyLayout(VStackLayout(alignment:.leading,spacing:10)) :
            AnyLayout(HStackLayout(alignment:.center,spacing:12))
        Button {
            guard review == nil, preparing == nil else { return }
            if kind == .candidate {
                failed = false
                preparing = UUID()
            } else { open() }
        } label: {
            layout {
                VStack(alignment:.leading,spacing:6) {
                    Text(hit.title).font(.body.weight(.medium)).lineLimit(compact && !size.isAccessibilitySize ? 2 : nil)
                        .fixedSize(horizontal:false,vertical:true)
                    if !groupedQuestion || kind != .question {
                        Text(kind.rawValue + (compact ? " · " + hit.meeting.title : ""))
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                if let ticket = preparing {
                    ProgressView().controlSize(.small).frame(minWidth:44,minHeight:44)
                        .accessibilityLabel("Checking task")
                        .task(id:ticket) {
                            let result = await model.prepareActionReview(hit)
                            guard !Task.isCancelled, preparing == ticket else { return }
                            preparing = nil
                            review = result
                        }
                } else if kind == .candidate {
                    Text("Review").font(.subheadline.weight(.medium)).fixedSize().padding(.horizontal,12)
                        .padding(.vertical,8).background(.white.opacity(0.09),in:Capsule())
                } else {
                    Image(systemName:"arrow.up.right").font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
            .multilineTextAlignment(.leading).padding(.vertical,12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if !hit.meeting.isPartial {
                Button(action:makeTask) { Label("Make task",systemImage:"checklist") }
            }
            Button(action:open) { Label("View transcript",systemImage:"text.alignleft") }
        }
        .sheet(item:$personal) { draft in PersonalTaskEditor(model:model,draft:draft) }
        .alert("Reopen the meeting to check the latest wording.",isPresented:$sourceChanged) {
            Button("OK",role:.cancel) {}
        }
        .disabled(preparing != nil || model.openingID != nil)
        .accessibilityHint(kind == .candidate ? "Review the suggested task." : "Read this in the transcript.")
        .onDisappear { preparing = nil }
        .onChange(of:hit) { _,_ in
            preparing = nil
            openAfterReview = nil
            review = nil
        }
        .onChange(of:model.libraryChange) { _,_ in
            if let current = review, !failed, !model.reviewIsCurrent(current) {
                openAfterReview = nil
                review = nil
            }
        }
        .sheet(item:$review,onDismiss:{
            let target = openAfterReview
            openAfterReview = nil
            if let requested = requestedTask {
                requestedTask = nil
                if requested == hit { makeTask() }
                return
            }
            if target == hit, model.deletingID == nil, model.openingID == nil { open() }
        }) { item in
            VStack(alignment:.leading,spacing:14) {
                HStack {
                    Text("Review task").font(.title2.bold()).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button { review = nil } label: {
                        Image(systemName:"xmark").frame(width:44,height:44).contentShape(Circle())
                    }.accessibilityLabel("Close")
                }
                ScrollView {
                    VStack(alignment:.leading,spacing:14) {
                        Text(item.hit.meeting.title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        if let proposed = item.proposed {
                            let deadline = BetaTaskDeadline(hit:proposed,locale:locale)
                            Text(deadline.title).font(.title3.weight(.semibold))
                            Text((proposed.ownerName ?? "Unassigned") + " · " + deadline.label).foregroundStyle(.secondary)
                            Divider()
                            Text("Confirming adds this task and verifies the transcript wording below.")
                                .font(.subheadline).foregroundStyle(.secondary)
                        } else {
                            Text(item.hit.title).font(.headline)
                            Text(guidance(item)).foregroundStyle(.secondary)
                            Divider()
                        }
                        ForEach(item.excerpts) { line in
                            VStack(alignment:.leading,spacing:6) {
                                if line.timingKnown {
                                    Text(MeetingPresentation.clock(line.start)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                }
                                Text(verbatim:line.text).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
                            }
                        }
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
                if item.proposed != nil {
                    Button {
                        guard review?.id == item.id, !failed else { return }
                        if model.confirmAction(item) { review = nil }
                        else { failed = true }
                    } label: {
                        Text("Confirm task").font(.headline).foregroundStyle(.black)
                            .frame(maxWidth:.infinity,minHeight:50).background(.white,in:Capsule())
                    }
                }
                ViewThatFits(in:.horizontal) {
                    HStack(spacing:22) { reviewLinks(item.hit) }.fixedSize(horizontal:true,vertical:false)
                    VStack(spacing:2) { reviewLinks(item.hit) }
                }.frame(maxWidth:.infinity)
            }
            .buttonStyle(.plain).padding(.horizontal,22).padding(.vertical,18)
            .preferredColorScheme(.dark)
            .presentationDetents(size.isAccessibilitySize || item.proposed != nil ? [.large] : [.medium,.large])
            .alert("Couldn’t save the task",isPresented:$failed) {
                Button("Close") { review = nil }
            } message: { Text("Reopen the meeting to check the latest wording.") }
        }
    }
}
#endif
