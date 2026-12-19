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
}

#if os(iOS)

/// Recorder and review UI. The host owns capture. MeetingProduct owns the saved review.
struct MeetingScreen: View {
    @ObservedObject var model: MeetingProduct
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = Page.transcript
    @State private var reviewOnly = false
    @State private var editing: EditRequest?
    @State private var evidenceIDs: [String] = []
    @State private var transcriptShown = false
    @State private var followsInitialResults = false
    @State private var returnToNote: Int?
    @State private var pendingDeletion: MeetingListItem?
    @State private var samples = [Float]()

    private enum Page: String, CaseIterable {
        case notes = "Notes", transcript = "Transcript"
    }

    private var palette: BuddyPalette { BuddyPalette(dark: scheme == .dark) }
    private var recording: Bool { model.phase == .recording }
    private var atRecordingLimit: Bool { model.usesLegacyCount && recording && model.seconds >= 330 }
    private var results: Bool { model.phase == .done }
    private var labels: [String] { model.speakerIDs }

    private func token(_ id: String) -> String {
        MeetingPresentation.badge(id, among: labels)
    }

    private func name(_ id: String) -> String {
        let badge = token(id)
        guard badge != "?" else { return "Speaker unclear" }
        if let alias = model.aliases[id], !alias.isEmpty { return alias }
        let value = model.displayName(id).trimmingCharacters(in: .whitespacesAndNewlines)
        return value == id || value.isEmpty ? "Speaker \(badge)" : value
    }

    private func speakerChoice(_ id: String) -> String {
        let label = name(id)
        let badge = token(id)
        return badge == "?" || label == "Speaker \(badge)" ? label : "\(badge) · \(label)"
    }

    private func uncertain(_ line: ReviewLine) -> Bool {
        MeetingPresentation.reviewMessage(line) != nil
    }

    private func stamp(_ line: ReviewLine) -> String {
        guard line.timingKnown, line.start.isFinite, line.start >= 0 else { return "Time unknown" }
        return clock(line.start)
    }

    private var errorMessage: String {
        model.alertText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var flagged: [Int] {
        model.lines.indices.filter { uncertain(model.lines[$0]) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if !errorMessage.isEmpty {
                inlineError
                    .padding(.horizontal, 18)
                    .padding(.bottom, 6)
            }
            if results {
                resultPages
            } else {
                recordingPage
            }
        }
        .background(palette.paper.ignoresSafeArea())
        .tint(palette.accent)
        .sheet(item: $editing) { request in
            MeetingEditor(request: request) { value in
                switch request.target {
                case .name(let label):
                    model.rename(label, to: value)
                case .phrase(let index):
                    if model.lines.indices.contains(index) {
                        returnToNote = nil
                        model.editText(index, to: value)
                    }
                }
            }
            .tint(palette.accent)
        }
        .onChange(of: model.draft) { _, _ in model.viewUpdated("draft") }
        .onChange(of: model.notesPanel != nil) { _, ready in
            guard ready else { return }
            if page == .notes {
                displayed("notes")
            } else if followsInitialResults && transcriptShown && editing == nil {
                page = .notes
            }
        }
        .onChange(of: model.phase, initial: true) { _, phase in
            pendingDeletion = nil
            if phase == .done {
                page = model.reviewing && model.notesPanel != nil && !model.isPartial ? .notes : .transcript
                followsInitialResults = !model.reviewing && !model.isPartial
            } else {
                page = .transcript
                transcriptShown = false
                followsInitialResults = false
                evidenceIDs = []
                returnToNote = nil
                reviewOnly = false
                editing = nil
            }
            if phase == .asking || phase == .idle {
                samples.removeAll(keepingCapacity: true)
            }
        }
        .onChange(of: model.seconds) { _, _ in
            guard recording else { return }
            samples.append(model.meter)
            if samples.count > 55 { samples.removeFirst(samples.count - 55) }
        }
    }


    /// A screen update can follow model completion. Report rendering from the
    /// corresponding mounted view, never from the generation callback.
    private func displayed(_ stage: String) {
        guard !model.reviewing, let meeting = model.meetingID else { return }
        Task { @MainActor in
            await Task.yield()
            guard meeting == model.meetingID, model.phase == .done else { return }
            if stage == "transcript" {
                guard page == .transcript, !model.lines.isEmpty else { return }
                model.viewUpdated("transcript")
                transcriptShown = true
                if followsInitialResults, model.notesPanel != nil, editing == nil {
                    page = .notes
                }
            } else if page == .notes, model.notesPanel != nil {
                model.viewUpdated("notes")
            }
        }
    }

    private var waitIndicator: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            if let wait = model.waitSinceStop {
                Text(String(format: "%.1f s since Stop", wait))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            if !(results && (typeSize.isAccessibilitySize || model.canUndo)) {
                Image(systemName: "bubble.left.and.bubble.right.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(palette.accent, palette.accent.opacity(0.42))
                    .font(.title2)
                    .accessibilityHidden(true)
            }
            Text("Buddy Notes")
                .font(.system(.title3, design: .rounded, weight: .bold))
                .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                .layoutPriority(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if results {
                if model.canUndo {
                    Button {
                        returnToNote = nil
                        model.undo()
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            Label("Undo", systemImage: "arrow.uturn.backward")
                                .font(.subheadline.weight(.semibold))
                                .fixedSize()
                            Image(systemName: "arrow.uturn.backward")
                                .font(.headline)
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .accessibilityLabel("Undo last edit")
                }
                Button { model.ready() } label: {
                    Text("Done")
                        .font(.headline)
                        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                        .frame(minHeight: 44)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .accessibilityHint("Return to recording and saved meetings.")
            } else if !typeSize.isAccessibilitySize {
                Label("On device", systemImage: "lock.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.muted)
            }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 52)
    }

    private var recordingPage: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                switch model.phase {
                case .idle:
                    setup
                case .recording:
                    live
                case .failed:
                    problem
                case .asking, .processing:
                    progress
                case .done:
                    EmptyView()
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 24)
            .frame(maxWidth: 620, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(UnitPoint(x: 0.5, y: model.phase == .idle ? 0.24 : 0.0), for: .alignment)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.phase == .idle || recording || model.phase == .failed {
                controls
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 8) {
                Text("New meeting")
                    .font(.largeTitle.bold())
                    .accessibilityAddTraits(.isHeader)
                readiness
                Text(model.usesLegacyCount ? "Place your phone between you. Record up to six minutes." : "Place your phone where it can hear everyone.")
                    .foregroundStyle(palette.muted)
            }
            if model.usesLegacyCount { legacyPicker }
            Label("Assign names to the voices after you stop.", systemImage: "person.crop.circle")
                .font(.subheadline)
                .foregroundStyle(palette.muted)
            if typeSize.isAccessibilitySize {
                Text("Record only with everyone’s permission.")
                    .font(.footnote)
                    .foregroundStyle(palette.muted)
            }
            historySection
        }
    }

    /// Only the count-taking prototype adapter can opt in to this control.
    private var legacyPicker: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Who’s here?")
                .font(.headline)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 10))
                : AnyLayout(HStackLayout(spacing: 10))
            layout {
                ForEach([2, 3], id: \.self) { number in
                    let selected = number == model.count
                    Button { model.count = number } label: {
                        VStack(spacing: 14) {
                            if !typeSize.isAccessibilitySize {
                                HStack(spacing: -6) {
                                    ForEach(0..<number, id: \.self) { index in
                                        let letter = ["A", "B", "C"][index]
                                        badge(letter).overlay {
                                            Circle().stroke(palette.card, lineWidth: 2)
                                        }
                                    }
                                }
                                .accessibilityHidden(true)
                            }
                            HStack(spacing: 6) {
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? palette.accent : palette.muted)
                                Text("\(number) people").font(.headline)
                            }
                        }
                        .padding(.vertical, typeSize.isAccessibilitySize ? 12 : 22)
                        .frame(maxWidth: .infinity)
                        .background(palette.card, in: .rect(cornerRadius: 20))
                        .overlay {
                            RoundedRectangle(cornerRadius: 20)
                                .stroke(selected ? palette.accent : .secondary.opacity(0.16),
                                        lineWidth: selected ? 2 : 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(number) people")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
    }

    private var readiness: some View {
        let message = model.readiness.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = model.canRecord ? "Ready to record" : "Recording unavailable"
        return Label(message.isEmpty ? fallback : message,
                     systemImage: model.canRecord ? "mic.fill" : "exclamationmark.circle")
            .font(.footnote.weight(.medium))
            .foregroundStyle(model.canRecord ? palette.accent : palette.warning)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var historySection: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            Label("Saved meetings", systemImage: "clock.arrow.circlepath")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if model.history.isEmpty {
                Text("Your saved meetings will appear here.")
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
            } else {
                ForEach(model.history, id: \.id) { item in
                    historyRow(item)
                }
            }
        }
        .confirmationDialog("Delete this meeting?", isPresented: deletionPresented,
                            titleVisibility: .visible, presenting: pendingDeletion) { item in
            Button("Delete meeting", role: .destructive) {
                // The dialog captures one immutable selection. Never delete by
                // list index, which can change if the stored history refreshes.
                pendingDeletion = nil
                guard model.phase == .idle,
                      model.history.contains(where: { $0.id == item.id }) else { return }
                model.delete(item.id)
            }
            Button("Cancel", role: .cancel) { pendingDeletion = nil }
        } message: { item in
            Text("“\(historyTitle(item))” · \(historyTime(item))\nThe saved meeting will be removed from this iPhone. This cannot be undone.")
        }
    }

    private var deletionPresented: Binding<Bool> {
        Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })
    }

    private func historyTitle(_ item: MeetingListItem) -> String {
        let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? "Meeting" : title
    }

    private func historyTime(_ item: MeetingListItem) -> String {
        item.date.formatted(date: .abbreviated, time: .shortened) + " · " + clock(item.duration)
    }

    private func historyRow(_ item: MeetingListItem) -> some View {
        HStack(spacing: 8) {
            Button { model.open(item.id) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    Text(historyTitle(item))
                        .font(.headline)
                        .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    Text(historyTime(item))
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(palette.muted)
                    if item.isPartial {
                        Label("Partial meeting", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(palette.warning)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Open this saved meeting.")
            Button {
                pendingDeletion = item
            } label: {
                Image(systemName: "trash")
                    .font(.body.weight(.medium))
                    .foregroundStyle(palette.recording)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(historyTitle(item)), \(historyTime(item))")
            .accessibilityHint("Asks for confirmation before deleting.")
        }
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 12)
        .background(palette.card, in: .rect(cornerRadius: 18))
    }

    private var inlineError: some View {
        // An unusually long storage or microphone error must not hide Stop.
        let maximum: CGFloat = typeSize.isAccessibilitySize ? 142 : 98
        return ViewThatFits(in: .vertical) {
            notice(errorMessage)
            ScrollView {
                notice(errorMessage)
            }
            .frame(height: maximum)
        }
        .frame(maxHeight: maximum, alignment: .top)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func notice(_ message: String, partial: Bool = false) -> some View {
        let color = partial ? palette.warning : palette.recording
        return Label(message, systemImage: partial ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(color)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(color.opacity(0.09), in: .rect(cornerRadius: 15))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(partial ? .isHeader : .isStaticText)
    }

    private var live: some View {
        VStack(spacing: 16) {
            Label(model.seconds > 0 ? "Recording" : "Starting microphone", systemImage: "circle.fill")
                .font(.headline)
                .foregroundStyle(palette.recording)
                .accessibilityAddTraits(.isHeader)
            timer
            VoiceWave(samples: samples, tint: palette.accent)
                .frame(height: 72)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 12) {
                Label("Live draft", systemImage: "text.alignleft")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)
                ScrollViewReader { proxy in
                    ScrollView {
                        Text(model.draft.isEmpty ? "Listening…" : model.draft)
                            .font(.title3)
                            .lineSpacing(4)
                            .foregroundStyle(model.draft.isEmpty ? palette.muted : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Color.clear.frame(height: 1).id("latest-draft").accessibilityHidden(true)
                    }
                    .frame(height: typeSize.isAccessibilitySize ? 220 : 160)
                    .scrollBounceBehavior(.basedOnSize)
                    .onChange(of: model.draft, initial: true) { _, _ in
                        proxy.scrollTo("latest-draft", anchor: .bottom)
                    }
                }
                Text("The latest words appear here. Speaker labels come after you stop.")
                    .font(.footnote)
                    .foregroundStyle(palette.muted)
            }
            .padding(20)
            .background(palette.card, in: .rect(cornerRadius: 22))
        }
        .frame(maxWidth: .infinity)
    }

    private var timer: some View {
        Text(clock(model.seconds))
            .font(.system(.largeTitle, design: .rounded, weight: .semibold))
            .fontWidth(.expanded)
            .monospacedDigit()
            .minimumScaleFactor(0.6)
            .lineLimit(1)
            .accessibilityLabel("Meeting duration")
            .accessibilityValue(clock(model.seconds))
    }

    private var progress: some View {
        VStack(spacing: 18) {
            ProgressView().controlSize(.large)
            if model.phase == .processing { waitIndicator }
            Text(model.subtitle)
                .font(.headline)
                .multilineTextAlignment(.center)
                .accessibilityAddTraits(.isHeader)
            if model.phase == .processing {
                Text("Keep Buddy Notes open while your iPhone works.")
                    .foregroundStyle(palette.muted)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.top, 46)
        .frame(maxWidth: .infinity)
    }

    private var problem: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Meeting interrupted", systemImage: "exclamationmark.circle")
                .font(.title2.bold()).foregroundStyle(palette.warning)
            Text(model.subtitle).fixedSize(horizontal: false, vertical: true)
            Button("Back to setup") { model.ready() }.frame(minHeight: 44)
        }
    }

    private var controls: some View {
        let retry = model.phase == .failed && model.canRetry
        let unavailable = !recording && !retry && !model.canRecord
        let stopping = recording
        let title = stopping ? "Stop" : retry ? "Retry analysis" : "Record"
        let symbol = recording ? "stop.fill" : retry ? "arrow.clockwise" : "mic.fill"
        let hint = recording ? "Finish recording and prepare the transcript."
            : retry ? "Use the existing recording." : "Start only with everyone’s permission."
        return VStack(spacing: 10) {
            if retry {
                Text("Retry with the audio retained on this iPhone.")
                    .font(.footnote)
                    .foregroundStyle(palette.muted)
            } else if atRecordingLimit {
                Label("Recording stops at 06:00", systemImage: "timer")
                    .font(.footnote.bold())
                    .foregroundStyle(palette.warning)
                    .accessibilityAddTraits(.isStaticText)
            } else if !typeSize.isAccessibilitySize {
                Text(recording ? "Keep the app open as you speak." : "Record only with everyone’s permission.")
                    .font(.footnote)
                    .foregroundStyle(palette.muted)
            }
            Button {
                if stopping {
                    model.stop()
                } else if retry {
                    model.retry()
                } else {
                    guard model.canRecord, model.phase == .idle || model.phase == .failed else { return }
                    if model.phase == .failed { model.ready() }
                    model.start()
                }
            } label: {
                Label(title, systemImage: symbol)
                    .font(.title3.bold())
                    .padding(.vertical, 16)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .foregroundStyle(Color.white)
                    .background(recording ? palette.stopButton : palette.recordButton, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(unavailable)
            .opacity(unavailable ? 0.52 : 1)
            .accessibilityHint(Text(unavailable ? model.readiness : hint))
        }
        .frame(maxWidth: 580)
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(palette.paper)
    }

    // MARK: Meeting review

    private var resultPages: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(Page.allCases, id: \.self) { item in
                    let selected = page == item
                    Button {
                        followsInitialResults = false
                        if item != page {
                            evidenceIDs = []
                            reviewOnly = false
                            page = item
                        }
                    } label: {
                        Text(item.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                            .multilineTextAlignment(.center)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .foregroundStyle(selected ? Color.primary : palette.muted)
                            .background(selected ? palette.selectedTab : .clear, in: .rect(cornerRadius: 13))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(.secondary.opacity(0.12), in: .rect(cornerRadius: 17))
            .padding(.horizontal, 18)
            .padding(.vertical, 4)

            if model.isPartial {
                notice(typeSize.isAccessibilitySize ? "Partial meeting" : "Partial meeting. Check the transcript for gaps.", partial: true)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 4)
            }
            if page == .notes {
                notePage
            } else {
                timeline
            }
        }
        .frame(maxWidth: 680)
        .frame(maxWidth: .infinity)
    }

    private var notePage: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Mount the one validated revision together, including actions
                // below the fold, before reporting a notes screen update.
                VStack(alignment: .leading, spacing: 14) {
                    meetingInfo
                    noteStatus
                    if let notes = model.notesPanel {
                        noteSections(notes)
                    }
                    processingDetails
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .onAppear {
                if model.notesPanel != nil { displayed("notes") }
                guard let index = returnToNote else { return }
                returnToNote = nil
                guard let entries = model.notesPanel?.items, entries.indices.contains(index) else { return }
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(index, anchor: .top)
                }
            }
        }
    }

    private var meetingInfo: some View {
        VStack(alignment: .leading, spacing: 10) {
            let number = model.voices
            let countText = number == 1 ? "1 voice" : "\(number) voices"
            Text("\(model.reviewing ? "Saved meeting" : "Meeting") · \(clock(model.seconds)) · \(countText)")
                .font(.subheadline.weight(.semibold)).monospacedDigit()
                .foregroundStyle(palette.muted)
            if !flagged.isEmpty || (model.usesLegacyCount && number != model.count) {
                Button {
                    followsInitialResults = false
                    evidenceIDs = []
                    returnToNote = nil
                    reviewOnly = !flagged.isEmpty
                    page = .transcript
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                        let count = flagged.count
                        Text(count == 0 ? "Check the number of voices" :
                            count == 1 ? "Review 1 turn" : "Review \(count) turns")
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption.bold())
                    }
                    .foregroundStyle(palette.warning)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(minHeight: 44)
                    .background(palette.warning.opacity(0.09), in: .rect(cornerRadius: 16))
                }
                .buttonStyle(.plain)
            }
        }
    }

    @ViewBuilder
    private var processingDetails: some View {
        let details = model.details.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !details.isEmpty || performanceText != nil {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 8) {
                    if let times = performanceText {
                        Text(times)
                    }
                    ForEach(Array(details.enumerated()), id: \.offset) { _, text in
                        Text(text)
                    }
                }
                .font(.footnote.monospacedDigit())
                .foregroundStyle(palette.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 8)
            } label: {
                Label("Processing details", systemImage: "info.circle")
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            .padding(.horizontal, 14)
            .background(palette.card, in: .rect(cornerRadius: 15))
        }
    }

    private var noteStatus: some View {
        let usable = !(model.notesPanel?.citedRows?.isEmpty ?? true)
        let retry = !model.notesBusy && !model.isPartial && !usable
        let fallback = model.notesPanel == nil ? "Notes unavailable." : "Notes available"
        let firstResult = usable && !model.notesBusy && !model.isPartial && model.visibleElapsed != nil
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if model.notesBusy { ProgressView() }
                Text(firstResult && !model.canUndo ? "Notes ready" : (model.notesStatus.isEmpty ? fallback : model.notesStatus))
                    .font(.subheadline)
                    .foregroundStyle(palette.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if !model.notesBusy && !model.isPartial {
                    Button {
                        returnToNote = nil
                        followsInitialResults = false
                        if retry && page == .transcript {
                            evidenceIDs = []
                            reviewOnly = false
                            page = .notes
                        }
                        model.regenerateNotes()
                    } label: {
                        if retry {
                            Text("Retry notes")
                                .font(.subheadline.bold())
                                .frame(minWidth: 68, minHeight: 44)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.headline)
                                .padding(4)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(palette.accent.opacity(0.09), in: Circle())
                        }
                    }
                    .accessibilityLabel(retry ? "Retry notes on this iPhone" : "Refresh notes")
                }
            }
            if model.notesBusy {
                waitIndicator
            } else if firstResult, let duration = model.visibleElapsed {
                Text(String(format: "First complete notes · %.2f s from Stop to screen update", duration))
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(palette.accent)
            }
        }
    }

    @ViewBuilder
    private func noteSections(_ notes: MeetingSummary) -> some View {
        let groups = Dictionary(grouping: notes.items.indices) { index in
            MeetingPresentation.group(notes.items[index], in: model.lines,
                                      speakerIDs: labels, partial: model.isPartial)
        }
        let overviewIDs = MeetingPresentation.sources(notes.citedRows ?? [], in: model.lines)
        let reviewIDs = Set((groups[.review] ?? []).flatMap { notes.items[$0].evidence })
        let overviewUncertain = model.isPartial || overviewIDs.contains {
            reviewIDs.contains($0) || uncertain(model.lines[$0 - 1])
        }
        if !overviewIDs.isEmpty && !overviewUncertain {
            overview(notes.overview, ids: overviewIDs)
        }
        ForEach(MeetingPresentation.Group.allCases, id: \.self) { group in
            let indices = groups[group] ?? []
            let hasOverview = group == .review && overviewUncertain && !overviewIDs.isEmpty
            if !indices.isEmpty || hasOverview {
                Text(group.rawValue)
                    .font(.headline)
                    .foregroundStyle(group == .review ? palette.warning : Color.primary)
                    .padding(.top, 4)
                    .accessibilityAddTraits(.isHeader)
                if hasOverview { overview(notes.overview, ids: overviewIDs) }
                ForEach(indices, id: \.self) { index in
                    noteCard(notes.items[index], index: index, group: group).id(index)
                }
            }
        }
    }

    private func overview(_ summary: String, ids: [Int]) -> some View {
        let words = summary.split(whereSeparator: \.isWhitespace).dropLast(ids.count)
        return Button {
            showSources(ids, from: nil)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                Text(words.joined(separator: " "))
                    .font(.title3.weight(.medium))
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                sourceLabel(ids)
            }
            .multilineTextAlignment(.leading)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("Open every supporting turn in the transcript.")
    }

    private func showSources(_ ids: [Int], from note: Int?) {
        let linked = MeetingPresentation.citedTurnIDs(ids, in: model.lines)
        guard !linked.isEmpty else { return }
        followsInitialResults = false
        reviewOnly = false
        evidenceIDs = linked
        returnToNote = note
        page = .transcript
    }

    private func sourceLabel(_ ids: [Int]) -> some View {
        let count = ids.count
        let text = count == 1 ? "1 source" : "\(count) sources"
        let start = ids.first.flatMap { id in
            model.lines.indices.contains(id - 1) ? stamp(model.lines[id - 1]) : nil
        }
        return Label(start.map { "\(text) · \($0)" } ?? text, systemImage: "text.quote")
            .font(.footnote.monospacedDigit().weight(.semibold))
            .foregroundStyle(palette.accent)
    }

    private func noteCard(_ note: SummaryEntry, index: Int, group: MeetingPresentation.Group) -> some View {
        let ids = MeetingPresentation.sources(note.evidence, in: model.lines)
        let review = group == .review
        let type = note.category.lowercased()
        let owner = model.ownerName(note)
        let date = MeetingPresentation.date(note)
        let isAction = type == "task" || type == "action"
        let isOpen = type == "open"
        return Button { showSources(ids, from: index) } label: {
            VStack(alignment: .leading, spacing: 10) {
                if review {
                    Label("Needs review", systemImage: "exclamationmark.circle.fill")
                        .font(.subheadline.bold())
                        .foregroundStyle(palette.warning)
                }
                if !ids.isEmpty {
                    Text(note.text)
                        .lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                    if let owner, !owner.isEmpty {
                        Label(review && note.dateNeedsReview != true ? "Check owner · \(owner)" : owner, systemImage: "person.fill")
                            .font(.subheadline.weight(.medium))
                    } else if isOpen {
                        Label("Unassigned", systemImage: "person.crop.circle.badge.questionmark")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.warning)
                    } else if isAction {
                        Label("Owner needs review", systemImage: "person.crop.circle.badge.questionmark")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.warning)
                    }
                    if isAction || isOpen || note.dateNeedsReview == true || note.due != nil {
                        Label(date, systemImage: "calendar")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(note.dateNeedsReview == true ? palette.warning : palette.muted)
                            .accessibilityLabel("Due date, \(date)")
                    }
                    Divider()
                    HStack(alignment: .center, spacing: 8) {
                        sourceLabel(ids)
                        Spacer(minLength: 0)
                        Image(systemName: "arrow.up.right").font(.caption.bold())
                            .foregroundStyle(palette.accent).accessibilityHidden(true)
                    }
                } else {
                    Text("The supporting turns are unavailable. Check the transcript.")
                        .foregroundStyle(palette.warning)
                }
            }
            .multilineTextAlignment(.leading)
            .padding(17)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(palette.card, in: .rect(cornerRadius: 20))
            .overlay {
                if review {
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(palette.warning.opacity(0.55), lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(ids.isEmpty)
        .accessibilityHint(ids.isEmpty ? "" : "Open every supporting turn in the transcript.")
    }

    private var visibleRows: [Int] {
        if !evidenceIDs.isEmpty { return MeetingPresentation.rowIndices(evidenceIDs, in: model.lines) }
        return reviewOnly ? flagged : Array(model.lines.indices)
    }

    private var timeline: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                if model.isPartial {
                    ForEach(Array(model.gaps.enumerated()), id: \.offset) { _, gap in
                        Text(gap)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.warning)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                if model.notesBusy || (!model.isPartial && (model.notesPanel?.citedRows?.isEmpty ?? true)) {
                    noteStatus
                }
                if evidenceIDs.isEmpty {
                    if !followsInitialResults || (transcriptShown && !model.notesBusy) { timelineTools }
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(evidenceIDs.count == 1 ? "Supporting turn" : "\(evidenceIDs.count) supporting turns")
                            .font(.headline).accessibilityAddTraits(.isHeader)
                        Button("Show full transcript") {
                            evidenceIDs = []
                            reviewOnly = false
                        }
                        .frame(minHeight: 44)
                    }
                }
                let rows = visibleRows
                if rows.isEmpty {
                    Text(reviewOnly ? "No more flagged turns." : "No matching turns.")
                        .foregroundStyle(palette.muted)
                        .padding(.vertical)
                }
                ForEach(rows, id: \.self) { index in
                    if model.lines.indices.contains(index) {
                        timelineRow(index, line: model.lines[index])
                            .id(model.lines[index].id)
                            .onAppear {
                                if rows.first == index { displayed("transcript") }
                            }
                    }
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
        }
        .id(evidenceIDs)
        .onScrollPhaseChange { _, phase in
            if phase == .interacting { followsInitialResults = false }
        }
    }

    private var timelineTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            let present = Set(model.lines.map(\.person))
            let assigned = labels.filter { present.contains($0) }
            if !assigned.isEmpty {
                Text("Rename this speaker")
                    .font(.headline).accessibilityAddTraits(.isHeader)
                let minimum: CGFloat = typeSize.isAccessibilitySize ? 260 : 103
                LazyVGrid(columns: [GridItem(.adaptive(minimum: minimum), alignment: .leading)],
                          alignment: .leading, spacing: 6) {
                    ForEach(assigned, id: \.self) { speaker in
                        Button { editName(speaker) } label: {
                            HStack(spacing: 5) {
                                badge(token(speaker))
                                Text(model.aliases[speaker] ?? "Name")
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                            }
                            .padding(.leading, 7)
                            .padding(.trailing, 10)
                            .frame(minHeight: 44)
                            .background(palette.card, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Rename \(speakerChoice(speaker)) in this meeting")
                    }
                }
                Text("Names apply throughout this meeting. Tap a speaker below to change one turn. Tap words to edit.")
                    .font(.footnote).foregroundStyle(palette.muted)
            }
            if !flagged.isEmpty || reviewOnly {
                Button {
                    followsInitialResults = false
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        reviewOnly.toggle()
                    }
                } label: {
                    Label(reviewOnly ? "Show all turns" : "Review flagged turns (\(flagged.count))",
                          systemImage: reviewOnly ? "text.alignleft" : "line.3.horizontal.decrease.circle")
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                }
            }
        }
        .padding(.bottom, 6)
    }

    private var performanceText: String? {
        var values: [String] = []
        if let first = model.realTime {
            values.append(String(format: "First draft %.1f s", first))
        }
        if let finish = model.elapsed {
            values.append(String(format: "Transcript %.1f s after stop", finish))
        }
        return values.isEmpty ? nil : values.joined(separator: " · ")
    }

    private func timelineRow(_ index: Int, line: ReviewLine) -> some View {
        let focused = evidenceIDs.contains(line.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Menu {
                    Section("Change this turn") {
                        ForEach(labels + ["?"], id: \.self) { speaker in
                            Button {
                                returnToNote = nil
                                followsInitialResults = false
                                model.relabel(index, as: speaker)
                            } label: {
                                if line.person == speaker {
                                    Label(speakerChoice(speaker), systemImage: "checkmark")
                                } else {
                                    Text(speakerChoice(speaker))
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 7) {
                        badge(token(line.person))
                        Text(name(line.person)).font(.subheadline.bold())
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .foregroundStyle(palette.speaker(token(line.person)))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Change this turn. Currently \(speakerChoice(line.person))")
                .simultaneousGesture(TapGesture().onEnded { followsInitialResults = false })
                Spacer(minLength: 0)
                Text(stamp(line))
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? 125 : 105, alignment: .trailing)
                    .layoutPriority(1)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .foregroundStyle(palette.muted)
            }
            if let reason = MeetingPresentation.reviewMessage(line) {
                Label(reason, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote.bold()).foregroundStyle(palette.warning)
            }
            Button {
                followsInitialResults = false
                editing = EditRequest(target: .phrase(index), initial: line.text,
                                      confirmsWording: line.uncertainWords)
            } label: {
                Text(line.text)
                    .lineSpacing(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(line.uncertainWords ? "Confirm or edit these words." : "Edit this line of the transcript.")
            editHistory(index: index)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(palette.card, in: .rect(cornerRadius: 18))
        .overlay {
            if focused {
                RoundedRectangle(cornerRadius: 18)
                    .stroke(palette.accent, lineWidth: 2)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func editHistory(index: Int) -> some View {
        // Edits refer to one-based evidence IDs. The model exposes the
        // original snapshot by the same zero-based index as the editor.
        if model.editedRows.contains(index + 1) {
            if let original = model.originalLine(index) {
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(original.person == "?" ? "Speaker uncertain" : "Speaker \(token(original.person))",
                              systemImage: "person.fill")
                            .font(.footnote.bold())
                            .foregroundStyle(palette.speaker(token(original.person)))
                        Text(original.text)
                            .font(.subheadline)
                            .foregroundStyle(palette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                } label: {
                    Label("Edited · Original line", systemImage: "clock.arrow.circlepath")
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .accessibilityHint("Expand to compare the original words and speaker.")
            } else {
                Label("Edited", systemImage: "pencil")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.muted)
            }
        }
    }

    private func badge(_ label: String) -> some View {
        let color = palette.speaker(label)
        return Text(label)
            .font(.subheadline.bold())
            .foregroundStyle(color)
            .padding(6)
            .frame(minWidth: 32, minHeight: 32)
            .dynamicTypeSize(...DynamicTypeSize.accessibility1)
            .background(color.opacity(0.12), in: Circle())
            .accessibilityHidden(true)
    }

    private func editName(_ label: String) {
        followsInitialResults = false
        editing = EditRequest(target: .name(label), initial: model.aliases[label] ?? "")
    }

    private func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "Time unknown" }
        let value = Int(seconds)
        return String(format: "%02d:%02d", value / 60, value % 60)
    }
}

private struct EditRequest: Identifiable {
    enum Target {
        case name(String), phrase(Int)
    }
    let id = UUID()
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

/// Samples the real input meter instead of animating a pre-drawn pattern.
private struct VoiceWave: View {
    let samples: [Float]
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Canvas { context, size in
            let count = 55
            let spacing = size.width / CGFloat(count)
            guard spacing > 0 else { return }
            let width = max(1, spacing * 0.54)
            let empty = count - samples.count
            for i in 0..<count {
                let index = i - empty
                let sample = reduceMotion ? samples.last ?? 0 : (index >= 0 ? samples[index] : 0)
                let level = CGFloat(min(1, sqrt(max(0, sample)) * 2.5))
                let height = max(3, size.height * level)
                let rect = CGRect(x: (CGFloat(i) + 0.5) * spacing - width / 2,
                                  y: (size.height - height) / 2, width: width, height: height)
                let opacity = index < 0 && !reduceMotion ? 0.18 : 0.88
                context.fill(Path(roundedRect: rect, cornerRadius: width / 2),
                             with: .color(tint.opacity(opacity)))
            }
        }
    }
}

private struct BuddyPalette {
    let dark: Bool
    var paper: Color {
        dark ? Color(red: 0.045, green: 0.079, blue: 0.084)
             : Color(red: 0.955, green: 0.965, blue: 0.952)
    }
    var card: Color { dark ? Color(red: 0.093, green: 0.143, blue: 0.148) : .white }
    var selectedTab: Color { dark ? Color(red: 0.17, green: 0.32, blue: 0.31) : .white }
    var muted: Color {
        dark ? Color(red: 0.72, green: 0.79, blue: 0.78)
             : Color(red: 0.33, green: 0.38, blue: 0.37)
    }
    var recordButton: Color { Color(red: 0.018, green: 0.347, blue: 0.325) }
    var stopButton: Color { Color(red: 0.728, green: 0.123, blue: 0.182) }
    var accent: Color { dark ? Color(red: 0.50, green: 0.91, blue: 0.82) : recordButton }
    var recording: Color { dark ? Color(red: 1, green: 0.53, blue: 0.54) : stopButton }
    var warning: Color {
        dark ? Color(red: 1, green: 0.79, blue: 0.48)
             : Color(red: 0.52, green: 0.25, blue: 0.018)
    }
    func speaker(_ label: String) -> Color {
        switch label {
        case "A", "1": return accent
        case "B", "2": return dark ? Color(red: 0.67, green: 0.77, blue: 1)
                              : Color(red: 0.16, green: 0.30, blue: 0.65)
        case "C", "3": return dark ? Color(red: 0.98, green: 0.68, blue: 0.85)
                              : Color(red: 0.56, green: 0.16, blue: 0.41)
        case "?": return warning
        default: return dark ? Color(red: 0.82, green: 0.74, blue: 1)
                             : Color(red: 0.40, green: 0.21, blue: 0.61)
        }
    }
}
#endif
