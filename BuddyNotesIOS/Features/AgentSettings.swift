#if os(iOS)
import SwiftUI

struct AgentSettingsView:View {
    @ObservedObject var model:MeetingProduct
    @ObservedObject private var link = AgentSync.shared
    @State private var server = ""
    @State private var pairingCode = ""
    @State private var selected:AgentProtocol.Client?
    @State private var confirm:Confirmation?
    @State private var pasted:AgentProtocol.Pairing?
    private enum Confirmation:String,Identifiable { case disconnect, local, preferPhone; var id:String { rawValue } }
    var body: some View {
        List {
            if let endpoint = link.endpoint {
                connected(endpoint)
            } else {
                pair
            }
            if let message = link.message {
                Section {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                    if link.conflict {
                        Button("Keep iPhone status") { confirm = .preferPhone }
                    }
                }
            }
            if link.connected {
                Section {
                    Button("Disconnect server",role:.destructive) { confirm = .disconnect }
                        .disabled(link.busy)
                    if link.message != nil {
                        Button("Forget on this iPhone only") { confirm = .local }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Color(white:0.037).ignoresSafeArea())
        .preferredColorScheme(.dark).tint(.white)
        .navigationTitle("Connected apps").navigationBarTitleDisplayMode(.inline)
        .task { await link.check(model) }
        .onDisappear { link.clearCode(); pairingCode = "" }
        .alert("Connect this server?",isPresented:Binding(get:{pasted != nil},set:{ if !$0 { pasted = nil }}),presenting:pasted) { pair in
            Button("Connect") {
                pairingCode = ""
                Task { await link.pair(pair,model:model) }
            }
            Button("Cancel",role:.cancel) {}
        } message: { pair in
            Text("Send all saved and future meeting text and tasks to \(pair.origin?.absoluteString ?? pair.server). Audio and remembered voices stay on this phone.")
        }
        .alert("Remove access?",isPresented:Binding(get:{selected != nil},set:{ if !$0 { selected = nil }}),presenting:selected) { client in
            Button("Remove",role:.destructive) { Task { await link.revoke(client) } }
            Button("Cancel",role:.cancel) {}
        } message: { client in
            Text("\(client.name) will lose access to your meetings and tasks.")
        }
        .confirmationDialog("Manage connection",isPresented:Binding(get:{ confirm != nil },set:{ if !$0 { confirm = nil }}),
                            titleVisibility:.visible,presenting:confirm) { action in
            switch action {
            case .preferPhone:
                Button("Use iPhone status for conflicting tasks") { Task { await link.sync(model,preferPhone:true) } }
            case .local:
                Button("Forget on this iPhone",role:.destructive) { Task { await link.disconnect(localOnly:true) } }
            case .disconnect:
                Button("Disconnect and clear server copy",role:.destructive) { Task { await link.disconnect() } }
            }
            Button("Cancel",role:.cancel) {}
        } message: { action in
            switch action {
            case .preferPhone: Text("A connected app made a different change. Keep the iPhone status for conflicting tasks and resume syncing.")
            case .local: Text("Stops syncing on this phone. The server may still have a copy, and connected apps can still access it. Revoke access on the server separately.")
            case .disconnect: Text("Disconnect all apps and clear the copy on the server. Your original meetings will stay on this iPhone.")
            }
        }
    }
    @ViewBuilder private var pair:some View {
        Section {
            Label("Your meetings in your assistant",systemImage:"point.3.connected.trianglepath.dotted")
                .font(.headline)
            Text("An assistant with MCP can search across meetings, read the original words and update tasks. Connect a Buddy Notes server to get started.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        Section {
            TextField("https://your-server",text:$server).keyboardType(.URL)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Pairing code",text:$pairingCode)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            let input = AgentProtocol.Pairing(server:server.trimmingCharacters(in:.whitespacesAndNewlines),
                                            code:pairingCode.trimmingCharacters(in:.whitespacesAndNewlines))
            Button { pasted = input } label: {
                if link.busy { ProgressView() } else { Text("Connect server") }
            }.disabled(link.busy || !input.valid)
        } header: { Text("Pair a server") } footer: {
            Text("Use the address and one-time code from your server, or open its pairing link on this iPhone. Pair only with a server you trust.")
        }
    }
    @ViewBuilder private func connected(_ endpoint:URL) -> some View {
        Section {
            HStack(spacing:12) {
                Image(systemName:"square.stack.3d.up").font(.title2).frame(width:32)
                VStack(alignment:.leading,spacing:4) {
                    Text("All meetings").font(.headline)
                    if let synced = link.syncDate {
                        Text("\(link.syncedCount) synced · \(synced.formatted(date:.abbreviated,time:.shortened))")
                    } else {
                        Text(link.busy ? "Syncing…" : "Waiting to sync")
                    }
                }.font(.caption)
                Spacer()
                if link.busy { ProgressView() }
                else {
                    Button { Task { await link.sync(model) } } label: {
                        Image(systemName:"arrow.clockwise").frame(width:40,height:44)
                    }.buttonStyle(.plain).accessibilityLabel("Sync now")
                }
            }
        } footer: { Text("Sync runs while Buddy Notes is open. Apps can use the most recent synced copy between updates.") }
        if !link.clients.isEmpty {
            Section("Apps with access") {
                ForEach(link.clients) { client in
                    HStack {
                        VStack(alignment:.leading,spacing:5) {
                            Text(client.name).font(.headline)
                            Text(access(client.scopes)).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Remove",role:.destructive) { selected = client }
                            .font(.footnote).disabled(link.busy)
                    }
                }
            }
        }
        Section {
            ShareLink(item:endpoint) {
                Label("Share connector link",systemImage:"square.and.arrow.up")
            }
            Text(endpoint.absoluteString).font(.footnote).foregroundStyle(.secondary)
                .textSelection(.enabled)
            Button { Task { await link.getCode() } } label: {
                Label("Get sign-in code",systemImage:"key")
            }.disabled(link.busy)
            if let code = link.code {
                TimelineView(.periodic(from:.now,by:1)) { context in
                    if context.date < link.expiry {
                        VStack(alignment:.leading,spacing:5) {
                            Text(code).font(.title2.weight(.medium).monospacedDigit()).tracking(3).privacySensitive()
                            Text("Enter on the approval page. Expires \(link.expiry,style:.relative) from now.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else { Text("Code expired. Request another when you’re ready.").font(.footnote) }
                }
            }
        } header: { Text("Add another app") } footer: {
            Text("In your assistant, add this URL as a custom MCP connector with OAuth. Enter the one-time code on the Buddy Notes approval page. Never send the code in a chat. Enable task status changes there if you want them.")
        }
    }
    private func access(_ scopes:[String]) -> String {
        let parts = [("read_summaries","Summaries"),("read_transcripts","Transcripts"),("read_actions","Tasks"),
                     ("update_action_status","Change status")]
        return parts.compactMap { scopes.contains($0.0) ? $0.1 : nil }.joined(separator:" · ")
    }
}
#endif
