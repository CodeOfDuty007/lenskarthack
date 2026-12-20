import Foundation
import CryptoKit

/// A narrow projection of one saved meeting. No record, audio, raw speaker
/// identity, review draft, search index or local file path is serialized.
enum BetaExchange {
    struct Fields: Equatable {
        var summary = false
        var transcript = false
        var actions = false
        var any: Bool { summary || transcript || actions }
    }
    struct Snapshot: Encodable {
        let schemaVersion = 1
        let meetings: [Meeting]
    }
    struct Meeting: Encodable {
        let id, date, title: String
        let summary: String?
        let transcript: [Line]?
        let actions: [Action]?
    }
    struct Line: Encodable { let id: String; let speaker: String?; let text: String }
    struct Action: Encodable {
        let id, title: String
        let owner, due: String?
        let status: String
        let version: Int
    }
    struct Feed: Decodable {
        let schemaVersion: Int
        let changes: [Change]
        let nextSince: Int
    }
    struct Change: Decodable {
        let sequence, expectedVersion, version: Int
        let meetingId, actionId, status, changedAt: String
    }
    typealias State = (status: String, version: Int)
    typealias Update = (hit: MeetingSearchHit, expectedVersion: Int, status: String, version: Int)
    static let statuses = ["open": "Open", "in_progress": "In progress", "done": "Done"]
    static let maxVersion = 9_007_199_254_740_991
    static let limit = 4 * 1024 * 1024
    enum Problem: LocalizedError {
        case unavailable, invalid, conflict, large, missing
        var errorDescription: String? {
            switch self {
            case .unavailable: "This selection is unavailable. Reopen the meeting and check its review flags."
            case .invalid: "The connected app returned an invalid task update."
            case .conflict: "These actions have changed. Sync again for the latest version."
            case .large: "This file exceeds the connector’s size limits. Try a smaller selection."
            case .missing: "A matching confirmed action could not be found. Nothing was applied."
            }
        }
    }
    static func actionID(_ hit: MeetingSearchHit) -> String {
        // A position alone could accidentally match a different regenerated task.
        let identity = [hit.meeting.id.uuidString, hit.source.input, String(hit.source.revision),
                        hit.title, hit.entry?.owner ?? "", hit.ownerName ?? "", hit.entry?.due ?? ""] + hit.turnIDs
        let payload = identity.map { "\($0.utf8.count)#\($0)" }.joined()
        return "a-" + SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func safeSummary(_ record: ReviewRecord) -> String? {
        let rows = record.view.lines
        guard let notes = record.validated, let ids = notes.citedRows, !ids.isEmpty,
              ids.allSatisfy({ n in
                  guard n > 0, n <= rows.count else { return false }
                  let line = rows[n-1]
                  return !line.voiceUnclear && !line.uncertainWords && (line.reviewReason ?? "").isEmpty
              }), !notes.items.contains(where: {
                  ($0.review || $0.dateNeedsReview == true) && !Set(ids).isDisjoint(with: $0.evidence)
              }) else { return nil }
        return notes.plainOverview
    }
    static func canIncludeTranscript(_ record: ReviewRecord) -> Bool {
        let lines = record.view.lines
        return !record.isPartial && record.gaps.isEmpty && record.pendingReviews.isEmpty && !lines.isEmpty &&
            !lines.contains { $0.uncertainWords || $0.text.isEmpty }
    }
    static func export(_ record: ReviewRecord, fields: Fields,
                       state: (MeetingSearchHit) -> State) throws -> Data {
        guard fields.any, !record.isPartial, record.gaps.isEmpty else { throw Problem.unavailable }
        let date = record.date.ISO8601Format()
        let summary = fields.summary ? safeSummary(record) : nil
        if fields.summary && summary == nil { throw Problem.unavailable }
        guard (summary?.unicodeScalars.count ?? 0) <= 65_536 else { throw Problem.large }
        var transcript: [Line]?
        if fields.transcript {
            guard canIncludeTranscript(record) else { throw Problem.unavailable }
            let view = record.view
            guard view.lines.count <= 10_000 else { throw Problem.large }
            var names = [String:String]()
            for (i,key) in record.speakerIDs.enumerated() { names[key] = view.names[key] ?? "Speaker \(i+1)" }
            transcript = try view.lines.enumerated().map { index, row in
                let name = row.voiceUnclear ? nil : names[row.person]
                guard row.text.unicodeScalars.count <= 32_768, (name?.unicodeScalars.count ?? 0) <= 256 else { throw Problem.large }
                return Line(id: "line-\(index+1)", speaker: name, text: row.text)
            }
        }
        var actions: [Action]?
        if fields.actions {
            guard let hits = MeetingSearchIndex(record).group?.actions, !hits.isEmpty else { throw Problem.unavailable }
            guard hits.count <= 1_000 else { throw Problem.large }
            var seen = Set<String>()
            actions = try hits.map { hit in
                let id = actionID(hit), current = state(hit)
                guard statuses[current.status] != nil, (1...maxVersion).contains(current.version),
                      seen.insert(id).inserted, !hit.title.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                else { throw Problem.unavailable }
                guard hit.title.unicodeScalars.count <= 512, (hit.ownerName?.unicodeScalars.count ?? 0) <= 256,
                      (hit.entry?.due?.unicodeScalars.count ?? 0) <= 256 else { throw Problem.large }
                return Action(id: id, title: hit.title, owner: hit.ownerName, due: hit.entry?.due,
                              status: current.status, version: current.version)
            }
        }
        // A generated library title may contain a quote from a field the user left off.
        let item = Meeting(id: record.id.uuidString, date: date, title: "Meeting " + String(date.prefix(10)),
                           summary: summary, transcript: transcript, actions: actions)
        let data = try JSONEncoder().encode(Snapshot(meetings: [item]))
        guard data.count <= limit else { throw Problem.large }
        return data
    }
    static func decode(_ data: Data) throws -> Feed {
        guard data.count <= limit else { throw Problem.large }
        guard let feed = try? JSONDecoder().decode(Feed.self, from:data), feed.schemaVersion == 1,
              feed.changes.count <= 500, (0...maxVersion).contains(feed.nextSince),
              feed.changes.isEmpty || feed.changes.last?.sequence == feed.nextSince else { throw Problem.invalid }
        var previous: Int?
        for row in feed.changes {
            guard row.sequence > 0, row.sequence <= maxVersion, previous.map({ row.sequence == $0 + 1 }) ?? true,
                  (1..<maxVersion).contains(row.expectedVersion), row.version == row.expectedVersion + 1,
                  statuses[row.status] != nil, UUID(uuidString: row.meetingId) != nil, row.actionId.count <= 256,
                  (try? Date(row.changedAt, strategy:.iso8601)) != nil else { throw Problem.invalid }
            previous = row.sequence
        }
        return feed
    }
    static func plan(_ feed: Feed, hits: [MeetingSearchHit],
                     state: (MeetingSearchHit) -> State) throws -> [Update] {
        let wanted = Set(feed.changes.map(\.meetingId))
        var index = [String:MeetingSearchHit]()
        for hit in hits where hit.kind == .actions && wanted.contains(hit.meeting.id.uuidString) {
            guard index.updateValue(hit, forKey: actionID(hit)) == nil else { throw Problem.conflict }
        }
        var working = [String:State]()
        return try feed.changes.map { row in
            guard let hit = index[row.actionId], hit.meeting.id.uuidString == row.meetingId else { throw Problem.missing }
            let existing = working[row.actionId] ?? state(hit)
            guard existing.version == row.expectedVersion, statuses[existing.status] != nil,
                  existing.status != row.status else { throw Problem.conflict }
            working[row.actionId] = (row.status, row.version)
            return (hit: hit, expectedVersion: row.expectedVersion, status: row.status, version: row.version)
        }
    }
}

#if os(iOS)
import SwiftUI
import AVFoundation
import UIKit

private let settingsInk = Color(white: 0.95)
private let settingsCanvas = Color(white: 0.037)
private let settingsSurface = Color(white: 0.108)
private let settingsSwitch = Color(white: 0.54)

/// The first Record tap owns the permission prompt. A microphone switch
/// may not exist in iPhone Settings until the user has made that choice.
private struct MicrophoneSetting {
    let status: String
    let help: String
    let opensSettings: Bool

    init(_ permission: AVAudioApplication.recordPermission) {
        switch permission {
        case .undetermined:
            status = "Ask on Record"
            help = "Tap Record to allow microphone access. You can import audio or video from Files without it."
            opensSettings = false
        case .granted:
            status = "Allowed"
            help = "Recording and notes work offline."
            opensSettings = true
        case .denied:
            status = "Denied"
            help = "Allow microphone access in Settings to record. You can still import audio or video from Files."
            opensSettings = true
        @unknown default:
            status = "Unavailable"
            help = "You can import audio or video from Files without microphone access."
            opensSettings = false
        }
    }
}

private extension View {
    func buddyPreferences() -> some View {
        self.listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .background(settingsCanvas.ignoresSafeArea())
            .environment(\.defaultMinListRowHeight, 51)
            .tint(settingsInk)
            .symbolRenderingMode(.monochrome)
    }
}

struct BetaSettingsView: View {
    nonisolated static let backgroundKey = "buddy.recording.continueInBackground"
    @AppStorage(BetaSettingsView.backgroundKey) private var keepRecording = false
    @ObservedObject var model: MeetingProduct
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var phase
    @AppStorage("meetings.showGrid") private var grid = true
    @AppStorage("buddy.recording.speakerCount") private var speakerCount = 0
    @AppStorage("buddy.beta.calendar") private var calendar = true
    @AppStorage("buddy.beta.reminders") private var reminders = true

    @State private var microphone = AVAudioApplication.shared.recordPermission
    @State private var settingsUnavailable = false

    // Mirror the recorder's Automatic fallback for older saved values.
    private var selectedSpeakers: Binding<Int> {
        Binding(get: { (2...4).contains(speakerCount) ? speakerCount : 0 },
                set: { speakerCount = $0 })
    }

    private var access: some View {
        let setting = MicrophoneSetting(microphone)
        return Section {
            if setting.opensSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                Button {
                    openURL(url) { accepted in settingsUnavailable = !accepted }
                } label: {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(setting.status)
                            Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold))
                                .accessibilityHidden(true)
                        }
                    } label: { Label("Microphone", systemImage: "mic") }
                }
                .accessibilityLabel("Microphone")
                .accessibilityValue(setting.status)
                .accessibilityHint("Opens this app’s settings on your iPhone.")
            } else {
                LabeledContent {
                    Text(setting.status)
                } label: { Label("Microphone", systemImage: "mic") }
                .accessibilityElement(children: .combine)
            }
            Toggle(isOn: $keepRecording) {
                Label("Record in background", systemImage: "lock.iphone")
            }
            .tint(settingsSwitch)
            .accessibilityHint("Applies to new recordings when the screen locks or you switch apps.")
            .accessibilityIdentifier("capture.continue")
        } header: { Text("Recording") } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if microphone != .granted { Text(setting.help) }
                Text(keepRecording
                     ? "The screen can lock while recording. Audio continues when you switch apps. Live captions resume when you return."
                     : "New recordings stop when you lock your iPhone or switch apps.")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .listRowBackground(settingsSurface)
        .alert("Couldn’t open Settings", isPresented: $settingsUnavailable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("On your iPhone, open Settings, then Privacy & Security and Microphone.")
        }
    }

    var body: some View {
        NavigationStack {
            List {
                access
                CaptureLanguageSection().listRowBackground(settingsSurface)
                Section {
                    NavigationLink {
                        BetaExternal(model:model)
                    } label: {
                        Label("Ask Ledger",systemImage:"bubble.left.and.text.bubble.right")
                    }.accessibilityIdentifier("buddy.ask")
                    NavigationLink { AgentSettingsView(model:model) } label: {
                        Label("Connected apps", systemImage:"point.3.connected.trianglepath.dotted")
                    }.accessibilityIdentifier("buddy.agents")
                    NavigationLink { PlanConnectView() } label: {
                        Label("ChatGPT",systemImage:"person.crop.circle")
                    }
                } header: { Text("Meeting assistant") } footer: {
                    Text("Ask Ledger searches your meetings with a connected ChatGPT account. Recording and notes work offline.")
                }.listRowBackground(settingsSurface)
                Section {
                    VoiceSettingsLink()
                    Picker(selection: selectedSpeakers) {
                        Text("Automatic").tag(0)
                        ForEach(2...4, id:\.self) { n in Text("\(n) speakers").tag(n) }
                    } label: { Label("Speakers", systemImage:"person.2") }
                    .accessibilityLabel("Speaker count")
                    Picker(selection: $grid) {
                        Text("Cards").tag(true)
                        Text("List").tag(false)
                    } label: { Label("Layout", systemImage: grid ? "square.grid.2x2" : "list.bullet") }
                } header: { Text("Meetings") } footer: {
                    Text("Speaker count applies to your next recording or import. Choose Automatic if you’re unsure.")
                }.listRowBackground(settingsSurface)

                Section {
                    Toggle(isOn: $calendar) { Label("Calendar", systemImage: "calendar") }.tint(settingsSwitch)
                        .accessibilityHint("Shows the Add to Calendar button on active tasks.")
                    if BetaTaskFlow.canAskForReminders(Bundle.main.object(forInfoDictionaryKey:"NSRemindersFullAccessUsageDescription")) {
                        Toggle(isOn: $reminders) { Label("Reminders", systemImage: "checklist") }.tint(settingsSwitch)
                            .accessibilityHint("Shows the Add to Reminders button on active tasks.")
                    }
                } header: { Text("Task suggestions") } footer: {
                    Text("Choose which buttons appear on active tasks. You review each addition before saving.")
                }.listRowBackground(settingsSurface)
            }
            .buddyPreferences()
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button { dismiss() } label: { Label("Done",systemImage:"checkmark") }
                        .accessibilityIdentifier("buddy.settings.done")
                }
            }
            .onChange(of: phase) { _, new in
                if new == .active { microphone = AVAudioApplication.shared.recordPermission }
            }
        }
        .tint(settingsInk)
        .preferredColorScheme(.dark)
    }
}

#endif
