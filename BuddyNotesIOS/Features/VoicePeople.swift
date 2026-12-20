import Foundation

/// Naming a speaker in the meeting and saving a voice for future matches
/// are separate choices. Losing the sample must only clear the latter.
struct VoiceNameDraft {
    enum Availability { case eligible, existing, unavailable, noSample }

    var text: String
    var remember = false
    var name: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    var issue: String? {
        if name.count > 48 { return "Use up to 48 characters for the name." }
        if name.rangeOfCharacter(from: .controlCharacters) != nil { return "Use a single line for the name." }
        return nil
    }
    var canSave: Bool { !name.isEmpty && issue == nil }

    func includesVoice(_ availability: Availability) -> Bool {
        remember && availability == .eligible
    }

    mutating func update(_ availability: Availability) {
        if remember && availability != .eligible { remember = false }
    }
}

#if os(iOS)
import SwiftUI
import UIKit

private extension View {
    func voiceListStyle() -> some View {
        listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(Color(white: 0.037).ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, 51)
            .tint(Color(white: 0.95))
            .symbolRenderingMode(.monochrome)
    }

    func refreshVoices(_ memory: VoiceMemory) -> some View {
        onAppear { memory.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                // Locking the phone clears the loaded names. A sheet can
                // remain visible across unlock without another onAppear.
                if memory.people.isEmpty || memory.unavailable { memory.refresh() }
            }
    }
}

private extension ReviewLine {
    var clearExample: Bool {
        !uncertainWords && !overlap && (reviewReason?.isEmpty ?? true) &&
            !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

private extension MeetingProduct {
    func voiceSource(_ speaker: String) -> String? {
        guard let name = aliases[speaker], record?.suggestedNames?[speaker] == name else { return nil }
        switch record?.nameOrigins?[speaker] {
        case "voice": return "Suggested by voice match"
        case "introduction": return "Suggested from introduction"
        default: return nil
        }
    }
}

struct VoicePeopleSheet: View {
    @ObservedObject var model: MeetingProduct
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size

    // Prefer the first clear excerpt. Don't offer a disputed caption as
    // identifying evidence just because it came before the clear examples.
    private var examples: (samples: [String: ReviewLine], counts: [String: Int]) {
        var selected = [String: ReviewLine]()
        var counts = [String: Int]()
        for line in model.lines where !line.voiceUnclear {
            counts[line.person,default:0] += 1
            if selected[line.person]?.clearExample != true { selected[line.person] = line }
        }
        return (selected, counts)
    }

    var body: some View {
        let (samples, counts) = examples
        NavigationStack {
            List {
                Section {
                    if samples.isEmpty {
                        Text("No confirmed speakers yet").foregroundStyle(.secondary)
                    }
                    ForEach(model.speakerIDs, id: \.self) { id in
                        if let example = samples[id] {
                            let excerpt = example.clearExample ? example.text : "Check this speaker’s words in the transcript."
                            NavigationLink {
                                VoicePersonEditor(model: model, speaker: id, example: excerpt,
                                                  counts: counts, examples: samples)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(MeetingPresentation.speaker(id, among: model.speakerIDs, aliases: model.aliases))
                                            .font(.headline)
                                        Spacer(minLength: 4)
                                        if let count = counts[id], !size.isAccessibilitySize {
                                            Text(count == 1 ? "1 turn" : "\(count) turns")
                                                .font(.caption.monospacedDigit()).foregroundStyle(Color(white: 0.73))
                                        }
                                    }
                                    if let source = model.voiceSource(id) {
                                        Text(source).font(.caption.weight(.medium)).foregroundStyle(Color(white: 0.74))
                                    }
                                    Text(excerpt).lineLimit(size.isAccessibilitySize ? nil : 2)
                                        .font(.subheadline).foregroundStyle(Color(white: 0.82))
                                }.padding(.vertical, 5)
                                .accessibilityElement(children: .combine)
                            }
                            .accessibilityHint("Name this person or combine duplicate speaker labels.")
                            .accessibilityIdentifier("voice.person.\(id)")
                        }
                    }
                } footer: {
                    if samples.isEmpty {
                        Text("Confirm who spoke in the transcript before adding a name.")
                    } else {
                        Text("Check each suggestion. Names apply to this meeting unless you choose to remember a voice.")
                    }
                }
                if case .combineVoice = model.record?.changes.last {
                    Section {
                        Button("Undo speaker merge", systemImage: "arrow.uturn.backward") { model.undo() }
                            .accessibilityIdentifier("voice.undoMerge")
                    }
                }
                Section { VoiceSettingsLink() }
            }
            .voiceListStyle()
            .navigationTitle("Speakers")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .preferredColorScheme(.dark)
        .onChange(of: model.meetingID) { _, _ in dismiss() }
        .privacySensitive()
    }
}

private struct VoicePersonEditor: View {
    @ObservedObject var model: MeetingProduct
    @ObservedObject private var memory = VoiceMemory.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var size
    let speaker: String
    let example: String
    let counts: [String:Int]
    let examples: [String:ReviewLine]
    private struct Merge: Identifiable {
        let id: String
        let name: String
        let revision: ReviewRecord.SourceRevision
        let count: Int
    }
    @State private var merge: Merge?
    @State private var sourceMeeting: UUID?
    @State private var draft: VoiceNameDraft
    @State private var removing = false
    @State private var error = ""

    init(model: MeetingProduct, speaker: String, example: String, counts: [String:Int], examples: [String:ReviewLine]) {
        self.counts = counts
        self.examples = examples
        self.model = model
        self.speaker = speaker
        self.example = example
        _sourceMeeting = State(initialValue: model.meetingID)
        _draft = State(initialValue: VoiceNameDraft(text: model.aliases[speaker] ?? ""))
    }

    private var verifiedTurns: Set<String> {
        Set(model.lines.lazy.filter {
            $0.person == speaker && $0.sourceSpeakerID == speaker && !$0.voiceUnclear && !$0.overlap
        }.map(\.id))
    }

    private var canEdit: Bool {
        model.phase == .done && model.deletingID == nil && sourceMeeting != nil &&
            model.meetingID == sourceMeeting && model.speakerIDs.contains(speaker)
    }

    private var nameIssue: String? { draft.issue ?? model.speakerNameIssue(speaker, draft.name) }

    private var availability: VoiceNameDraft.Availability {
        if memory.unavailable { return .unavailable }
        let name = draft.name
        if memory.people.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return .existing
        }
        guard canEdit, let meeting = sourceMeeting, !model.isPartial,
              memory.canRemember(speaker, meeting: meeting, verifiedTurns: verifiedTurns) else { return .noSample }
        return .eligible
    }

    var body: some View {
        let option = availability
        let includesVoice = draft.includesVoice(option)
        Form {
            Section {
                Text(example).lineLimit(size.isAccessibilitySize ? nil : 5).font(.subheadline).foregroundStyle(Color(white: 0.82))
                TextField("Name", text: $draft.text)
                    .textContentType(.name)
                    .textInputAutocapitalization(.words)
                    .autocorrectionDisabled()
                    .accessibilityLabel("Speaker name")
                    .accessibilityHint(nameIssue ?? "Updates this speaker’s name throughout the meeting.")
                    .accessibilityIdentifier("voice.name")
            } footer: {
                if let issue = nameIssue {
                    Text(issue)
                } else if let source = model.voiceSource(speaker), model.aliases[speaker] == draft.name {
                    Text(source + ". Check the name before saving.")
                } else {
                    Text("Changing this name updates all of this speaker’s turns in this meeting.")
                }
            }
            Section {
                if option == .eligible {
                    Toggle("Remember this voice", isOn: $draft.remember)
                        .tint(Color(white: 0.53))
                        .accessibilityHint("Save a voice profile on this iPhone for future meetings. Ask the speaker first.")
                        .accessibilityIdentifier("voice.remember")
                } else {
                    VoiceSettingsLink()
                }
            } footer: {
                switch option {
                case .existing:
                    Text("This name is already saved. Naming this speaker won’t replace the remembered voice.")
                case .eligible:
                    Text("Ask the speaker first. Ledger saves a voice profile on this iPhone for future suggestions. It doesn’t save audio.")
                case .unavailable:
                    Text("Remembered voices are unavailable. You can still name this speaker for this meeting.")
                case .noSample:
                    Text("You can still name this speaker. Remembering a voice requires clear speech from the latest complete recording or import, available for up to 15 minutes.")
                }
            }
            if counts.count > 1, let count = counts[speaker] {
                Section {
                    Menu {
                        ForEach(model.speakerIDs.filter { $0 != speaker && counts[$0] != nil }, id: \.self) { target in
                            let name = MeetingPresentation.speaker(target, among:model.speakerIDs, aliases:model.aliases)
                            Button {
                                guard canEdit, let revision = model.record?.sourceRevision else { return }
                                merge = Merge(id:target, name:name, revision:revision, count:count)
                            } label: {
                                Text(name)
                                if let sample = examples[target], sample.clearExample {
                                    Text(sample.text).lineLimit(1)
                                }
                            }
                        }
                    } label: {
                        Label("Same speaker as…", systemImage:"person.2")
                    }
                    .accessibilityIdentifier("voice.merge")
                    .disabled(!canEdit || draft.name != (model.aliases[speaker] ?? "") || draft.remember)
                    .confirmationDialog("Combine speaker labels?", isPresented: Binding(
                        get: { merge != nil }, set: { if !$0 { merge = nil } }
                    ), titleVisibility: .visible, presenting: merge) { candidate in
                        Button("Combine with \(candidate.name)") {
                            if model.combineVoice(speaker, into:candidate.id, at:candidate.revision) {
                                dismiss()
                            } else {
                                error = model.alertText.isEmpty ? "The meeting changed. Reopen Speakers and try again." : model.alertText
                            }
                        }
                        Button("Cancel", role:.cancel) {}
                    } message: { candidate in
                        let turns = candidate.count == 1 ? "1 turn" : "\(candidate.count) turns"
                        Text("Move \(turns) to \(candidate.name) in this meeting and refresh notes. Uncertain speakers and remembered voices stay unchanged. You can undo this edit.")
                    }
                } footer: {
                    if draft.name != (model.aliases[speaker] ?? "") || draft.remember {
                        Text("Save or clear your changes before combining speakers.")
                    } else {
                        Text("Use this if one person was given two labels.")
                    }
                }
            }
            if model.aliases[speaker] != nil {
                Section {
                    Button("Remove name from meeting", role: .destructive) { removing = true }
                        .disabled(!canEdit)
                        .confirmationDialog("Remove this name from the meeting?", isPresented: $removing,
                                            titleVisibility: .visible) {
                            Button("Remove name", role: .destructive) { removeName() }
                        } message: {
                            Text("This speaker’s turns will use their original label. Remembered voices stay unchanged.")
                        }
                }
            }
        }
        .voiceListStyle()
        .navigationTitle("Speaker name")
        .navigationBarTitleDisplayMode(.inline)
        .refreshVoices(memory)
        .onChange(of: option) { _, next in draft.update(next) }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(includesVoice ? "Save & remember" : "Save") { save() }
                    .disabled(!canEdit || !draft.canSave || nameIssue != nil)
                    .accessibilityLabel(includesVoice ? "Save name and remember voice" : "Save name for this meeting")
            }
        }
        .alert("Check this name", isPresented: Binding(
            get: { !error.isEmpty }, set: { if !$0 { error = "" } }
        )) { Button("OK", role: .cancel) {} } message: { Text(error) }
    }

    private func removeName() {
        guard canEdit else { return }
        model.clearSpeakerName(speaker)
        guard model.aliases[speaker] == nil, model.alertText.isEmpty else {
            error = model.alertText.isEmpty ? "Couldn’t remove the name. Reopen this meeting and try again." : model.alertText
            return
        }
        dismiss()
    }

    private func save() {
        guard canEdit, let id = sourceMeeting, draft.canSave, nameIssue == nil else { return }
        guard !draft.remember || draft.includesVoice(availability) else {
            draft.remember = false
            error = "This voice can no longer be remembered. Tap Save to keep the name for this meeting."
            return
        }
        let clean = draft.name
        if model.aliases[speaker] != clean {
            model.rename(speaker, to: clean)
            guard model.aliases[speaker] == clean, model.alertText.isEmpty else {
                error = model.alertText.isEmpty ? "Choose a different name." : model.alertText
                return
            }
        }
        if draft.remember {
            do { try memory.remember(speaker, meeting: id, verifiedTurns: verifiedTurns, name: clean) }
            catch {
                draft.remember = false
                self.error = "The name applies to this meeting only. " + error.localizedDescription
                return
            }
        }
        dismiss()
    }
}

struct VoiceSettingsLink: View {
    @ObservedObject private var memory = VoiceMemory.shared
    var body: some View {
        let count = memory.people.count
        NavigationLink {
            VoiceSettingsView()
        } label: {
            LabeledContent {
                Text(memory.unavailable ? "Unavailable" : "\(count)").foregroundStyle(.secondary)
            } label: {
                Label("Remembered voices", systemImage: "person.wave.2")
            }
        }
        .refreshVoices(memory)
        .accessibilityLabel("Remembered voices")
        .accessibilityValue(memory.unavailable ? "Unavailable" : count == 1 ? "1 saved voice" : "\(count) saved voices")
        .accessibilityHint("Manage voice profiles saved on this iPhone.")
        .accessibilityIdentifier("voice.settings")
    }
}

private struct VoiceSettingsView: View {
    @ObservedObject private var memory = VoiceMemory.shared
    @State private var renaming: VoiceMemory.Person?
    @State private var draft = ""
    @State private var forgetting: VoiceMemory.Person?
    @State private var forgetAll = false
    @State private var error = ""

    var body: some View {
        List {
            Section {
                if memory.unavailable {
                    Button("Retry loading voices") { memory.refresh() }
                        .accessibilityHint("Unlock your iPhone and try loading the saved voice profiles again.")
                } else if memory.people.isEmpty {
                    Text("No remembered voices").foregroundStyle(.secondary)
                } else {
                    ForEach(memory.people) { person in
                        HStack {
                            Text(person.name)
                            Spacer()
                            Menu {
                                Button("Rename", systemImage: "pencil") {
                                    draft = person.name
                                    renaming = person
                                }
                                Button("Forget voice", systemImage: "trash", role: .destructive) {
                                    forgetting = person
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle").frame(width: 44, height: 44).contentShape(Rectangle())
                            }.accessibilityLabel("Options for \(person.name)")
                                .accessibilityHint("Rename or forget this voice.")
                        }
                    }
                }
            } footer: {
                if memory.unavailable {
                    Text("Unlock your iPhone and try again. Your saved voices couldn’t be loaded.")
                } else {
                    Text("Open your latest meeting and tap Meeting options (…), then Speakers. Choose a speaker and enter a name. Turn on Remember this voice only with their permission.")
                }
            }
            if !memory.people.isEmpty || memory.unavailable {
                Section {
                    Button("Forget all voices", role: .destructive) { forgetAll = true }
                } footer: {
                    Text("Changes affect future matches. Names in saved transcripts stay as they are.")
                }
            }
        }
        .voiceListStyle()
        .navigationTitle("Remembered voices")
        .navigationBarTitleDisplayMode(.inline)
        .privacySensitive()
        .refreshVoices(memory)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataWillBecomeUnavailableNotification)) { _ in
            renaming = nil
            draft = ""
            forgetting = nil
            forgetAll = false
        }
        .alert("Rename remembered voice", isPresented: Binding(
            get: { renaming != nil }, set: { if !$0 { renaming = nil } }
        ), presenting: renaming) { person in
            TextField("Name", text: $draft).textInputAutocapitalization(.words).autocorrectionDisabled()
                .accessibilityLabel("Remembered name")
            Button("Save") { act { try memory.rename(person.id, to: draft) } }
                .disabled(!VoiceNameDraft(text: draft).canSave)
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Use up to 48 characters. This only changes future suggestions.")
        }
        .confirmationDialog("Forget this voice?", isPresented: Binding(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }
        ), titleVisibility: .visible, presenting: forgetting) { person in
            Button("Forget \(person.name)", role: .destructive) { act { try memory.forget(person.id) } }
        } message: { _ in
            Text("This removes the saved voice profile from this iPhone. Names in existing transcripts stay unchanged.")
        }
        .confirmationDialog("Forget all saved voices on this iPhone?", isPresented: $forgetAll,
                            titleVisibility: .visible) {
            Button("Forget all voices", role: .destructive) { act { try memory.forgetAll() } }
        } message: {
            if memory.unavailable {
                Text("The list couldn’t be loaded. This removes every saved voice profile from this iPhone, including those you can’t see.")
            } else {
                Text("This removes every saved voice profile from this iPhone. Names in existing transcripts stay unchanged.")
            }
        }
        .alert("Couldn’t update voices", isPresented: Binding(
            get: { !error.isEmpty }, set: { if !$0 { error = "" } }
        )) { Button("OK", role: .cancel) {} } message: { Text(error) }
    }

    private func act(_ operation: () throws -> Void) {
        do { try operation() } catch { self.error = error.localizedDescription }
    }
}
#endif
