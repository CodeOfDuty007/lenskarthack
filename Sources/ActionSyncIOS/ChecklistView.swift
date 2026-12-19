// COMPILE-UNVERIFIED — requires the iOS 17 SDK and SwiftUI.
#if os(iOS) && canImport(SwiftUI)
import ActionSync
import Foundation
import SwiftUI

/// Only the outbox can attest to delivery of the current edit across all
/// enabled destinations. The host can supply its latest status by item ID.
public enum ChecklistSyncStatus: Sendable {
    case pending, synced, failed
}

@MainActor
public struct ChecklistView: View {
    private let store: ChecklistStore
    private let directory: URL?
    private let status: [String: ChecklistSyncStatus]
    @State private var items: [ActionItem] = []
    @State private var enabled: [String: Set<ActionDestinationKind>] = [:]
    @State private var editing: ActionItem?
    @State private var message: String?
    @State private var loading = true

    /// Pass nil for directory if the host already imports saved meetings.
    public init(store: ChecklistStore,
                directory: URL? = URL.applicationSupportDirectory.appendingPathComponent("BuddyMeetings"),
                status: [String: ChecklistSyncStatus] = [:]) {
        self.store = store
        self.directory = directory
        self.status = status
    }

    public var body: some View {
        NavigationStack {
            List {
                let review = items.filter(\.needsReview)
                if !review.isEmpty {
                    Section("Needs review") {
                        ForEach(review) { item in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(item.meetingTitle).font(.caption).foregroundStyle(.secondary)
                                row(item)
                            }
                        }
                    }
                }
                ForEach(meetings) { first in
                    let id = first.meetingID
                    Section {
                        DisclosureGroup("Sync destinations") {
                            ForEach(ActionDestinationKind.allCases, id: \.self) { kind in
                                Toggle(label(kind), isOn: Binding(
                                    get: { enabled[id]?.contains(kind) == true },
                                    set: { value in
                                        mutate { try await store.setDestination(kind, enabled: value, for: id) }
                                    }))
                            }
                            Text("Only confirmed tasks and open items can sync. Decisions stay on this device.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        ForEach(items.filter { $0.meetingID == id && !$0.needsReview }) { item in
                            row(item)
                        }
                    } header: {
                        VStack(alignment: .leading) {
                            Text(first.meetingTitle)
                            Text(first.meetingDate, style: .date)
                        }
                    }
                }
            }
            .overlay {
                if loading && items.isEmpty { ProgressView() }
                else if items.isEmpty {
                    ContentUnavailableView("No actions yet", systemImage: "checklist",
                                           description: Text("Pull to refresh saved meeting summaries."))
                }
            }
            .navigationTitle("Checklist")
            .task { await refresh() }
            .refreshable { await refresh() }
            .sheet(item: $editing) { item in
                ChecklistEditor(item: item, store: store) {
                    editing = nil
                    await reload()
                }
            }
            .alert("Checklist", isPresented: Binding(get: { message != nil },
                                                   set: { if !$0 { message = nil } })) {
                Button("OK") { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    private var meetings: [ActionItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.meetingID).inserted }
    }

    private func label(_ kind: ActionDestinationKind) -> String {
        switch kind {
        case .eventKit: return "EventKit"
        case .notion: return "Notion"
        case .aws: return "AWS"
        }
    }

    private func badge(_ item: ActionItem) -> Text {
        if item.kind == .decision { return Text("Info") }
        if item.needsReview { return Text("On hold") }
        guard enabled[item.meetingID]?.isEmpty == false else { return Text("Local") }
        switch status[item.id] {
        case .pending: return Text("Pending")
        case .synced: return Text("Synced")
        case .failed: return Text("Sync failed")
        case nil: return Text("Sync enabled")
        }
    }

    private func row(_ item: ActionItem) -> some View {
        HStack(alignment: .top, spacing: 12) {
            if item.kind == .decision {
                Image(systemName: "info.circle").accessibilityLabel("Decision")
            } else {
                Button {
                    mutate { try await store.toggleDone(id: item.id) }
                } label: {
                    Image(systemName: item.done ? "checkmark.circle.fill" : "circle").font(.title2)
                }
                .accessibilityLabel(item.done ? "Mark incomplete" : "Mark done")
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(item.text).strikethrough(item.done)
                if let owner = item.owner { Text(owner).font(.subheadline) }
                if let due = item.dueText {
                    Text(due).font(.subheadline)
                    if item.dueDate == nil { Text("No scheduled date").font(.caption) }
                }
                HStack {
                    badge(item).font(.caption).padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.quaternary, in: Capsule())
                    if item.needsReview {
                        Button("Confirm") { mutate { try await store.confirmReview(id: item.id) } }
                    }
                }
            }
            Spacer()
            if item.kind != .decision {
                Button { editing = item } label: { Image(systemName: "pencil") }
                    .accessibilityLabel("Edit action")
            }
        }
        .buttonStyle(.borderless)
    }

    private func mutate(_ operation: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await operation() }
            catch { message = "Couldn’t save this change. Refresh and try again." }
            await reload()
        }
    }

    private func refresh() async {
        loading = true
        if let directory {
            do {
                let scan = try await Task.detached(priority: .utility) {
                    try ChecklistImporter.scan(directory: directory)
                }.value
                for meeting in scan.meetings { try await store.upsert(meeting) }
                if scan.failedFileCount > 0 { message = "Some saved meetings couldn’t be read." }
            } catch { message = "Couldn’t refresh saved meetings. Your local checklist is still available." }
        }
        await reload()
        loading = false
    }

    private func reload() async {
        let current = await store.list()
        var preferences: [String: Set<ActionDestinationKind>] = [:]
        for item in current where preferences[item.meetingID] == nil {
            preferences[item.meetingID] = await store.destinations(for: item.meetingID)
        }
        enabled = preferences
        items = current
    }
}

@MainActor
private struct ChecklistEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State var item: ActionItem
    let store: ChecklistStore
    let saved: @MainActor () async -> Void
    @State private var failed = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                TextField("Action", text: $item.text, axis: .vertical)
                TextField("Owner", text: Binding(get: { item.owner ?? "" },
                                                set: { item.owner = $0.isEmpty ? nil : $0 }))
                Section {
                    TextField("Due", text: Binding(get: { item.dueText ?? "" },
                                                  set: { item.dueText = $0.isEmpty ? nil : $0 }))
                } footer: {
                    Text("Dates are relative to the meeting. Include a weekday and AM or PM for a timed deadline.")
                }
                if failed { Text("Couldn’t save. Check the action and retry.").foregroundStyle(.red) }
            }
            .navigationTitle("Edit action")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            do {
                                try await store.edit(id: item.id, text: item.text, owner: item.owner, dueText: item.dueText)
                                await saved()
                            } catch { failed = true }
                            saving = false
                        }
                    }
                    .disabled(saving || item.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
#endif
