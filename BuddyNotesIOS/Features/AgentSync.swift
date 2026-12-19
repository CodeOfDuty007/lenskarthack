#if os(iOS)
import SwiftUI
import Foundation

@MainActor
final class AgentSync:ObservableObject {
    typealias API = AgentProtocol
    static let shared = AgentSync()
    @Published private(set) var origin:URL?
    @Published private(set) var clients = [API.Client]()
    @Published private(set) var busy = false
    @Published private(set) var syncDate:Date?
    @Published private(set) var syncedCount = 0
    @Published private(set) var conflict = false
    @Published var message:String?
    @Published var pairing:API.Pairing?
    @Published private(set) var code:String?
    @Published private(set) var expiry = Date.distantPast
    private var remoteRevision:Int?
    private var lastLibrary:Int?
    private var lastTasks:Int?
    private var requestSync = true
    private var nextRetry = Date.distantPast
    private var polling = false
    private var linked:API.Connection?
    private let tasks = BetaTaskState.shared
    private let pairFile = URL.applicationSupportDirectory.appendingPathComponent("BuddyPair.json")
    private var filePairing = false
    var endpoint:URL? { origin?.appendingPathComponent("mcp") }
    var connected:Bool { origin != nil }
    private init() { restore() }
    private func restore() {
        do {
            linked = try API.readConnection()
            origin = linked?.origin
        } catch { message = API.Issue.storage.localizedDescription }
    }
    func offer(_ url:URL) {
        guard !connected, !busy, let config = API.Pairing.parse(url) else { return }
        filePairing = false
        pairing = config
    }
    /// A signed development build can receive a short-lived pairing offer via
    /// Xcode. It is always presented to the owner before the first sync.
    func checkPairing() {
        if linked == nil { restore() }
        guard !connected, pairing == nil, !busy,
              let meta = try? pairFile.resourceValues(forKeys:[.fileSizeKey,.isRegularFileKey,.isSymbolicLinkKey]),
              meta.isRegularFile == true, meta.isSymbolicLink != true, let size = meta.fileSize, size <= 4096,
              let raw = try? Data(contentsOf:pairFile),
              let candidate = try? JSONDecoder().decode(API.Pairing.self,from:raw), candidate.valid else { return }
        filePairing = true
        pairing = candidate
    }
    func dismissOffer() {
        if filePairing { try? FileManager.default.removeItem(at:pairFile) }
        filePairing = false
        pairing = nil
    }
    private func run(_ operation:() async throws -> Void) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        do { try await operation() }
        catch is CancellationError { requestSync = true }
        catch let issue as API.Issue {
            if case .conflict = issue { conflict = true }
            message = issue.localizedDescription
            nextRetry = .now.addingTimeInterval(15)
        }
        catch is MeetingProjection.Failure { message = API.Issue.record.localizedDescription }
        catch is BetaExchange.Problem {
            message = API.Issue.conflict.localizedDescription
            conflict = true
        }
        catch {
            message = API.Issue.connection.localizedDescription
            nextRetry = .now.addingTimeInterval(15)
        }
    }
    func pair(_ request:API.Pairing, model:MeetingProduct) async {
        guard !busy, !connected else { return }
        dismissOffer()
        await run {
            guard request.valid, let service = request.origin else { throw API.Issue.invalid }
            let answer:API.Paired = try await API.call("pair",at:service,body:JSONEncoder().encode(["code":request.code]))
            guard (20...1024).contains(answer.deviceToken.utf8.count), !answer.deviceToken.contains(where:\.isWhitespace)
            else { throw API.Issue.invalid }
            let link = API.Connection(origin:service,token:answer.deviceToken)
            try API.save(link)
            linked = link
            origin = service
            requestSync = true
            conflict = false
            nextRetry = .distantPast
            try await send(model,preferPhone:false)
        }
    }
    private func send(_ model:MeetingProduct,preferPhone:Bool) async throws {
        guard var link = linked, canSync(model) else { requestSync = true; return }
        let local = model.libraryChange, changes = tasks.version
        let visible = Set(model.history.map(\.id))
        var ledger = [String:BetaExchange.State]()
        for hit in model.actionGroups.flatMap(\.actions) {
            let stored = tasks.connectorState(hit)
            if stored.version > 0 { ledger[BetaExchange.actionID(hit)] = stored }
        }
        let snapshot = try await Task.detached(priority:.utility) { [ledger] in
            let recordList = try MeetingHistory().records()
            guard recordList.unreadable == 0, Set(recordList.items.map(\.id)) == visible else { throw API.Issue.record }
            return try API.project(records:recordList.items,states:ledger)
        }.value
        try Task.checkCancellation()
        guard canSync(model), model.libraryChange == local, changes == tasks.version else { requestSync = true; return }
        guard link.version < BetaExchange.maxVersion else { throw API.Issue.expired }
        link.version += 1
        try API.save(link)
        linked = link
        let response:API.Response = try await API.call("sync",at:link.origin,token:link.token,body:snapshot.data,
                                                        version:link.version,preferPhone:preferPhone)
        try Task.checkCancellation()
        guard canSync(model), model.libraryChange == local, changes == tasks.version else { requestSync = true; return }
        let updates = response.updates ?? []
        if !updates.isEmpty {
            let plan = try API.plan(updates,hits:model.actionGroups.flatMap(\.actions),state:tasks.connectorState)
            guard tasks.applyConnectorChanges(plan) else { throw API.Issue.conflict }
        }
        clients = response.clients
        remoteRevision = response.revision
        syncDate = .now
        syncedCount = snapshot.count
        lastLibrary = local
        lastTasks = changes
        requestSync = !updates.isEmpty
        conflict = false
        nextRetry = .distantPast
    }
    private func canSync(_ model:MeetingProduct) -> Bool {
        !model.loadingHistory && model.deletingID == nil && !model.notesBusy && (model.phase == .idle || model.phase == .done)
    }
    func sync(_ model:MeetingProduct,preferPhone:Bool = false) async {
        guard connected else { return }
        await run { try await send(model,preferPhone:preferPhone) }
    }
    func check(_ model:MeetingProduct, force:Bool = false) async {
        guard let link = linked, !conflict, !busy, !polling, canSync(model),
              force || Date() >= nextRetry else { return }
        if force || requestSync || model.libraryChange != lastLibrary || tasks.version != lastTasks {
            await sync(model)
            return
        }
        polling = true
        defer { polling = false }
        do {
            let response:API.Response = try await API.call("status",at:link.origin,token:link.token)
            guard !Task.isCancelled, linked?.token == link.token, !busy else { return }
            clients = response.clients
            if remoteRevision != response.revision { await sync(model) }
        } catch {
            if !Task.isCancelled {
                requestSync = true
                nextRetry = .now.addingTimeInterval(15)
                message = (error as? API.Issue ?? .connection).localizedDescription
            }
        }
    }
    func getCode() async {
        guard let link = linked else { return }
        await run {
            clearCode()
            let data:API.AccessCode = try await API.call("code",at:link.origin,token:link.token,body:Data("{}".utf8))
            guard (6...10).contains(data.code.count), data.code.allSatisfy(\.isNumber),
                  (1...900).contains(data.expiresIn) else { throw API.Issue.invalid }
            code = data.code
            expiry = Date().addingTimeInterval(TimeInterval(data.expiresIn))
        }
    }
    func clearCode() { code = nil; expiry = .distantPast }
    func revoke(_ client:API.Client) async {
        guard let link = linked else { return }
        await run {
            let result:API.Confirmation = try await API.call("revoke",at:link.origin,token:link.token,
                                                               body:JSONEncoder().encode(["id":client.id]))
            guard result.ok else { throw API.Issue.unavailable }
            clients.removeAll { $0.id == client.id }
        }
    }
    func disconnect(localOnly:Bool = false) async {
        guard let link = linked else { return }
        await run {
            if !localOnly {
                let result:API.Confirmation = try await API.call("disconnect",at:link.origin,token:link.token,body:Data("{}".utf8))
                guard result.ok else { throw API.Issue.unavailable }
            }
            try API.save(nil)
            linked = nil
            origin = nil
            clients = []
            lastTasks = nil
            lastLibrary = nil
            remoteRevision = nil
            syncDate = nil
            syncedCount = 0
            conflict = false
            clearCode()
        }
    }
}

struct AgentSyncDriver:ViewModifier {
    @ObservedObject var model: MeetingProduct
    @Environment(\.scenePhase) private var scene
    @ObservedObject private var link = AgentSync.shared
    @ObservedObject private var tasks = BetaTaskState.shared
    @State private var timerTask:Task<Void,Never>?
    private var offer:Binding<Bool> {
        Binding(get:{ link.pairing != nil && model.phase == .idle && model.deletingID == nil },
                set:{ if !$0 { link.dismissOffer() } })
    }
    func body(content:Content) -> some View {
        content
            .onOpenURL { link.offer($0) }
            .task(id:scene) {
                guard scene == .active else { return }
                link.checkPairing()
                await link.check(model,force:true)
                while !Task.isCancelled {
                    do { try await Task.sleep(for:.seconds(12)) } catch { return }
                    guard !Task.isCancelled else { return }
                    if link.connected { await link.check(model) }
                    else if model.phase == .idle { link.checkPairing() }
                }
            }
            .onChange(of:model.libraryChange) { _,_ in schedule() }
            .onChange(of:model.phase) { _,_ in schedule() }
            .onChange(of:model.notesBusy) { _,_ in schedule() }
            .onChange(of:tasks.version) { _,_ in schedule() }
            .alert("Connect all meetings?",isPresented:offer,presenting:link.pairing) { pair in
                Button("Connect") { Task { await link.pair(pair,model:model) } }
                Button("Cancel", role:.cancel) { link.dismissOffer() }
            } message: { pair in
                Text("Share saved and future summaries, transcripts and tasks with \(pair.origin?.absoluteString ?? pair.server). Only connect a server you trust. Audio and remembered voices stay on your phone.")
            }
    }
    private func schedule() {
        guard scene == .active, link.connected else { return }
        timerTask?.cancel()
        timerTask = Task {
            do { try await Task.sleep(for:.milliseconds(620)) } catch { return }
            guard !Task.isCancelled else { return }
            await link.check(model)
        }
    }
}
#endif
