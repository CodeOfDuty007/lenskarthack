import SwiftUI

/// Recorder and review UI. The host owns capture. MeetingProduct owns the saved review.
struct MeetingScreen: View {
    @ObservedObject var model: MeetingProduct
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var page = Page.notes
    @State private var reviewOnly = false
    @State private var editing: EditRequest?
    @State private var focusLine: Int?
    @State private var returnToNote: Int?
    @State private var pendingDeletion: MeetingListItem?
    @State private var samples = [Float]()

    private enum Page: String, CaseIterable {
        case notes = "Notes", transcript = "Transcript"
    }

    private var palette: BuddyPalette { BuddyPalette(dark: scheme == .dark) }
    private var recording: Bool { model.phase == .recording }
    private var atRecordingLimit: Bool { recording && model.seconds >= 330 }
    private var results: Bool { model.phase == .done }
    private var labels: [String] {
        let third = model.count == 3 || model.lines.contains { $0.person == "C" }
        return third ? ["A", "B", "C"] : ["A", "B"]
    }

    private func name(_ label: String) -> String {
        if label == "?" { return "Unsure" }
        let value = model.displayName(label).trimmingCharacters(in: .whitespacesAndNewlines)
        return value == label || value.isEmpty ? "Speaker \(label)" : value
    }

    private func speakerChoice(_ speaker: String) -> String {
        let alias = name(speaker)
        return speaker == "?" || alias == "Speaker \(speaker)" ? alias : "\(speaker) · \(alias)"
    }

    private func uncertainSpeaker(_ line: ReviewLine) -> Bool {
        line.voiceUnclear
    }

    private func reviewMessage(_ line: ReviewLine) -> String? {
        let reason = line.reviewReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !reason.isEmpty { return reason }
        if uncertainSpeaker(line) && line.uncertainWords { return "Check speaker and wording" }
        if uncertainSpeaker(line) { return "Confirm speaker" }
        return line.uncertainWords ? "Check wording" : nil
    }

    private func uncertain(_ line: ReviewLine) -> Bool {
        reviewMessage(line) != nil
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
            if ready { model.viewUpdated("notes") }
        }
        .onChange(of: model.phase) { _, phase in
            if phase == .done { model.viewUpdated("transcript") }
            pendingDeletion = nil
            if phase != .done {
                page = .notes
                focusLine = nil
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
                .disabled(model.notesBusy)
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
                Text("Place your phone between you. Record up to six minutes.")
                    .foregroundStyle(palette.muted)
            }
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

    private var readiness: some View {
        let message = model.readiness.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = model.canRecord ? "Ready to record" : "Recording unavailable"
        return Label(message.isEmpty ? fallback : message,
                     systemImage: model.canRecord ? "checkmark.circle.fill" : "exclamationmark.circle")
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
                Text(model.draft.isEmpty ? "Listening…" : model.draft)
                    .font(.title3)
                    .lineSpacing(4)
                    .foregroundStyle(model.draft.isEmpty ? palette.muted : .primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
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
            if model.phase == .processing { timer }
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
        let title = recording ? "Stop" : retry ? "Retry analysis" : "Record"
        let symbol = recording ? "stop.fill" : retry ? "arrow.clockwise" : "mic.fill"
        let hint = recording ? "Finish recording and prepare the transcript."
            : retry ? "Use the existing recording." : "Start only with everyone’s permission."
        return VStack(spacing: 10) {
            if retry {
                Text("Your recording is still available in memory.")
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
                if recording {
                    model.stop()
                } else if retry {
                    model.retry()
                } else {
                    guard model.canRecord else { return }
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
                        if item != page {
                            focusLine = nil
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
                notice(typeSize.isAccessibilitySize ? "Partial meeting" : "Partial meeting. Some speech may be missing.", partial: true)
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
                LazyVStack(alignment: .leading, spacing: 14) {
                    meetingInfo
                    noteStatus
                    if let notes = model.notesPanel {
                        if !notes.overview.isEmpty {
                            overview(notes.overview)
                        }
                        ForEach(Array(notes.items.enumerated()), id: \.offset) { index, note in
                            noteCard(note, index: index).id(index)
                        }
                    }
                    processingDetails
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .onAppear {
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
            if !flagged.isEmpty || number != model.count {
                Button {
                    focusLine = nil
                    returnToNote = nil
                    reviewOnly = !flagged.isEmpty
                    page = .transcript
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "person.crop.circle.badge.questionmark")
                        let count = flagged.count
                        Text(count == 0 ? "Check the number of voices" :
                            count == 1 ? "Review 1 line" : "Review \(count) lines")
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
        HStack(spacing: 10) {
            if model.notesBusy { ProgressView() }
            let fallback = model.notesPanel == nil ? "Generate notes from the transcript." : "Notes on this iPhone"
            Text(model.notesStatus.isEmpty
                 ? (model.notesBusy ? "Writing notes on this iPhone…" : fallback)
                 : model.notesStatus)
                .font(.subheadline)
                .foregroundStyle(palette.muted)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if !model.notesBusy {
                Button { model.regenerateNotes() } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.headline)
                        .padding(4)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.accent.opacity(0.09), in: Circle())
                }
                .accessibilityLabel(model.notesPanel == nil ? "Generate notes" : "Refresh notes")
            }
        }
    }

    /// LocalBrief emits its overview citations as trailing space-separated IDs.
    /// Resolve only valid local rows, never links or arbitrary meeting commands.
    private func overview(_ summary: String) -> some View {
        var words = summary.split(separator: " ")
        var ids: [Int] = []
        while let last = words.last, last.first == "[", last.last == "]",
              let id = Int(last.dropFirst().dropLast()), id > 0, id <= model.lines.count {
            ids.insert(id, at: 0)
            words.removeLast()
        }
        let links = ids.map { ($0, model.lines[$0 - 1]) }
        return VStack(alignment: .leading, spacing: 8) {
            Text(ids.isEmpty ? summary : words.joined(separator: " "))
                .font(.title3.weight(.medium))
                .lineSpacing(3)
                .textSelection(.enabled)
            if !links.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 170 : links.contains { !$0.1.timingKnown } ? 142 : 85))],
                          alignment: .leading, spacing: 6) {
                    ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                        let (id, line) = link
                        Button { jump(to: id, from: nil) } label: {
                            Label(stamp(line), systemImage: "text.quote")
                                .font(.footnote.monospacedDigit().weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(palette.accent.opacity(0.08), in: .rect(cornerRadius: 14))
                        }
                        .accessibilityLabel("Source, \(stamp(line)), \(name(line.person)). \(line.text)")
                        .accessibilityHint("Jump to this line in the transcript.")
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func jump(to id: Int, from note: Int?) {
        guard id > 0, id <= model.lines.count else { return }
        reviewOnly = false
        focusLine = id - 1
        returnToNote = note
        page = .transcript
    }

    private func sourceRow(_ line: ReviewLine, id: Int, item: Int, duplicate: Bool) -> some View {
        Button { jump(to: id, from: item) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        Image(systemName: "text.quote")
                        Text(stamp(line)).monospacedDigit()
                        Text(name(line.person))
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(palette.speaker(line.person))
                    if !duplicate {
                        Text(line.text)
                            .font(.subheadline)
                            .foregroundStyle(palette.muted)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.caption.bold()).foregroundStyle(palette.accent)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Source, \(stamp(line)), \(name(line.person)). \(line.text)")
        .accessibilityHint("Jump to this line in the transcript.")
    }

    private func noteCard(_ note: SummaryEntry, index: Int) -> some View {
        let category = note.category.trimmingCharacters(in: .whitespacesAndNewlines)
        let style = categoryStyle(category)
        let ids = note.evidence.filter { $0 > 0 && $0 <= model.lines.count }
        let links = ids.map { ($0, model.lines[$0 - 1]) }
        let needsReview = note.review || links.contains { uncertain($0.1) }
        let openItem = category.lowercased().contains("open") || category.lowercased().contains("question")
        let needsAssignment = style.isTask || openItem
        let date = NoteDate.display(note, sources: links.map { $0.1.text })
        let owner = note.owner?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let title = ["open": "Open question", "review": "Check wording", "dropped": "Dropped idea",
                     "task": "Action", "decision": "Decision"][category.lowercased()]
        let fallback = category.isEmpty ? "Note" : category.prefix(1).uppercased() + category.dropFirst()
        return VStack(alignment: .leading, spacing: 10) {
            Label(title ?? fallback,
                  systemImage: style.symbol)
                .font(.subheadline.bold())
                .foregroundStyle(style.tint)
                .accessibilityAddTraits(.isHeader)
            Text(note.text)
                .font(.body)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if !owner.isEmpty, owner != "?" {
                HStack(spacing: 8) {
                    if ["A", "B", "C"].contains(owner) {
                        badge(owner)
                        Text(name(owner))
                    } else {
                        Label(owner, systemImage: "person")
                    }
                }
                .font(.subheadline.weight(.medium))
            } else if needsAssignment {
                Label("Unassigned", systemImage: "person.crop.circle.badge.questionmark")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(palette.warning)
            }
            if needsAssignment || date == "Date needs review" || (note.due != nil && date != "No date") {
                Label(date, systemImage: date == "Date needs review" ? "calendar.badge.exclamationmark" : "calendar")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(date == "Date needs review" ? palette.warning : palette.muted)
                    .accessibilityLabel("Due date, \(date)")
            }
            if needsReview && date != "Date needs review" {
                Label("Needs review", systemImage: "exclamationmark.circle.fill")
                    .font(.footnote.bold())
                    .foregroundStyle(palette.warning)
            }
            if !links.isEmpty {
                Divider()
                ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                    let (id, line) = link
                    sourceRow(line, id: id, item: index, duplicate: line.text == note.text)
                }
            }
        }
        .padding(17)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.card, in: .rect(cornerRadius: 20))
    }

    private func categoryStyle(_ category: String) -> (symbol: String, tint: Color, isTask: Bool) {
        let key = category.lowercased()
        if key.contains("drop") || key.contains("cancel") || key.contains("reject") {
            return ("xmark.circle", palette.muted, false)
        }
        if key.contains("open") || key.contains("question") {
            return ("questionmark.circle", palette.warning, false)
        }
        if key.contains("task") || key.contains("action") || key.contains("commit") {
            return ("checklist", palette.speaker("B"), true)
        }
        if key.contains("decision") || key.contains("agree") {
            return ("checkmark.circle.fill", palette.accent, false)
        }
        if key.contains("review") || key.contains("flag") {
            return ("exclamationmark.circle", palette.warning, false)
        }
        return ("text.alignleft", palette.accent, false)
    }

    private var timeline: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    timelineTools
                    let rows = reviewOnly ? flagged : Array(model.lines.indices)
                    if rows.isEmpty {
                        Text(reviewOnly ? "No more flagged labels." : "No transcript available.")
                            .foregroundStyle(palette.muted)
                            .padding(.vertical)
                        if reviewOnly {
                            Button("Show full transcript") { reviewOnly = false }
                                .frame(minHeight: 44)
                        }
                    }
                    ForEach(rows, id: \.self) { index in
                        if model.lines.indices.contains(index) {
                            timelineRow(index, line: model.lines[index]).id(index)
                        }
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
            }
            .onAppear {
                guard let index = focusLine, model.lines.indices.contains(index) else { return }
                Task { @MainActor in
                    await Task.yield()
                    proxy.scrollTo(index, anchor: .center)
                }
            }
        }
    }

    private var timelineTools: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rename speakers")
                .font(.headline).accessibilityAddTraits(.isHeader)
            let layout = typeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
                : AnyLayout(HStackLayout(spacing: 6))
            layout {
                ForEach(labels, id: \.self) { speaker in
                    Button { editName(speaker) } label: {
                        HStack(spacing: 5) {
                            badge(speaker)
                            let value = model.displayName(speaker)
                            Text(value == speaker || value == "Speaker \(speaker)" || value.isEmpty ? "Name" : value)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 1)
                        }
                        .padding(.leading, 7)
                        .padding(.trailing, 10)
                        .frame(minHeight: 44)
                        .background(palette.card, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Rename \(speakerChoice(speaker)) everywhere")
                }
            }
            Text("Names apply throughout. Tap a speaker below to reassign one line. Tap words to edit.")
                .font(.footnote).foregroundStyle(palette.muted)
            if !flagged.isEmpty || reviewOnly {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                        reviewOnly.toggle()
                        focusLine = nil
                    }
                } label: {
                    Label(reviewOnly ? "Show all lines" : "Review flagged lines (\(flagged.count))",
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
        let focused = index == focusLine
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Menu {
                    Section("Reassign this line") {
                        ForEach(labels + ["?"], id: \.self) { speaker in
                            Button {
                                returnToNote = nil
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
                        badge(line.person)
                        Text(name(line.person)).font(.subheadline.bold())
                        Image(systemName: "chevron.down").font(.caption2.bold())
                    }
                    .foregroundStyle(palette.speaker(line.person))
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("Reassign this line. Currently \(speakerChoice(line.person))")
                Spacer(minLength: 0)
                Text(stamp(line))
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: typeSize.isAccessibilitySize ? 125 : 105, alignment: .trailing)
                    .layoutPriority(1)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility1)
                    .foregroundStyle(palette.muted)
            }
            if let reason = reviewMessage(line) {
                Label(reason, systemImage: "exclamationmark.circle.fill")
                    .font(.footnote.bold()).foregroundStyle(palette.warning)
            }
            Button {
                editing = EditRequest(target: .phrase(index), initial: line.text)
            } label: {
                Text(line.text)
                    .lineSpacing(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Edit this line of the transcript.")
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
                        Label(original.person == "?" ? "Speaker uncertain" : "Speaker \(original.person)",
                              systemImage: "person.fill")
                            .font(.footnote.bold())
                            .foregroundStyle(palette.speaker(original.person))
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
        let current = model.displayName(label)
        let value = current == label || current == "Speaker \(label)" ? "" : current
        editing = EditRequest(target: .name(label), initial: value)
    }

    private func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int32.max) else { return "Time unknown" }
        let value = Int(seconds)
        return String(format: "%02d:%02d", value / 60, value % 60)
    }
}

/// Display only. A missing date and a disputed date require different cues.
/// A resolved change can have several source dates but one authoritative due.
private enum NoteDate {
    static func display(_ note: SummaryEntry, sources: [String]) -> String {
        let due = note.due?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let alternatives = #"(?i)\b(?:mon(?:day)?|tue(?:sday)?|wed(?:nesday)?|thu(?:rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?|today|tomorrow|कल|सोमवार|मंगलवार|बुधवार|गुरुवार|शुक्रवार|शनिवार|रविवार)\b"#
        let options = alternatives + #"\s*(?:,?\s*(?:or|ya|या|versus|vs\.?)|/)\s*"# + alternatives
        let explicitConflict = #"(?i)\b(?:conflicting (?:dates?|deadlines?)|(?:dates?|deadlines?) (?:conflict|unclear|needs? review|disputed|in conflict)|(?:unclear|disputed) (?:date|deadline))\b"#
        func disputed(_ phrase: String) -> Bool {
            phrase.range(of: options, options: .regularExpression) != nil ||
                phrase.range(of: explicitConflict, options: .regularExpression) != nil
        }
        if disputed(due) || disputed(note.text) { return "Date needs review" }
        if !due.isEmpty && !["?", "none", "n/a", "unknown", "no date"].contains(due.lowercased()) {
            return due
        }
        return sources.contains(where: disputed) ? "Date needs review" : "No date"
    }
}

private struct EditRequest: Identifiable {
    enum Target {
        case name(String), phrase(Int)
    }
    let id = UUID()
    let target: Target
    let initial: String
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
        case .name: return "Rename speaker"
        case .phrase: return "Edit transcript"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch request.target {
                case .name(let label):
                    Section {
                        TextField("Name", text: $draft)
                            .textContentType(.name)
                            .textInputAutocapitalization(.words)
                            .autocorrectionDisabled()
                            .focused($focused)
                            .submitLabel(.done)
                            .onSubmit { commit() }
                    } footer: {
                        Text("This changes the name for Speaker \(label) throughout this meeting.")
                    }
                case .phrase:
                    Section {
                        TextField("Spoken words", text: $draft, axis: .vertical)
                            .lineLimit(3...12)
                            .focused($focused)
                    } footer: {
                        Text("Only this line changes. Check the notes after saving.")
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
                    Button("Save") { commit() }.disabled(clean.isEmpty)
                }
            }
            .onAppear { focused = true }
        }
    }

    private func commit() {
        guard !clean.isEmpty else { return }
        if clean != request.initial { save(clean) }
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
        case "A": return accent
        case "B": return dark ? Color(red: 0.67, green: 0.77, blue: 1)
                              : Color(red: 0.16, green: 0.30, blue: 0.65)
        case "C": return dark ? Color(red: 0.98, green: 0.68, blue: 0.85)
                              : Color(red: 0.56, green: 0.16, blue: 0.41)
        default: return warning
        }
    }
}
