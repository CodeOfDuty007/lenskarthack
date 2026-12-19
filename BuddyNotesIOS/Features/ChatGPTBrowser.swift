#if os(iOS)
import SwiftUI
import AuthenticationServices
import Network
import UIKit

/// The local application's browser session stays active while NWListener handles
/// the HTTP redirect on this phone. It never binds to the surrounding network.
@MainActor
final class PlanBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    struct Result {
        let client, code:String
        let attempt:PlanFlow.Attempt
    }
    private var listener:NWListener?
    private var browser:ASWebAuthenticationSession?
    private var timeout:Task<Void,Never>?
    private var continuation:CheckedContinuation<Result,Error>?
    private var attempt:PlanFlow.Attempt?
    private var finished = false
    private var anchor:UIWindow?
    private var connections = [ObjectIdentifier:NWConnection]()

    func presentationAnchor(for session:ASWebAuthenticationSession) -> ASPresentationAnchor {
        // The strong anchor is installed before the session starts.
        anchor!
    }
    func signIn(host:String, previous:PlanFlow.Registration?, hint:String?) async throws -> Result {
        anchor = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow
        guard anchor != nil else { throw PlanIssue.callback }
        let options = NWParameters.tcp
        options.requiredLocalEndpoint = .hostPort(host:"127.0.0.1",port:.any)
        options.requiredInterfaceType = .loopback
        let listener = try NWListener(using:options)
        self.listener = listener
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                listener.stateUpdateHandler = { [weak self] state in
                    Task { @MainActor in
                        guard let self, !self.finished else { return }
                        if case .failed = state { self.end(.failure(PlanIssue.callback)) }
                        if case .ready = state, self.attempt == nil {
                            guard let port = self.listener?.port else { self.end(.failure(PlanIssue.callback)); return }
                            do {
                                let attempt = try PlanFlow.Attempt(port:port.rawValue,host:host,previous:previous)
                                self.attempt = attempt
                                let url = try attempt.authorize(hint:hint)
                                let session = ASWebAuthenticationSession(url:url,callbackURLScheme:nil) { [weak self] _, _ in
                                    Task { @MainActor in self?.end(.failure(PlanIssue.cancelled)) }
                                }
                                session.presentationContextProvider = self
                                self.browser = session
                                if !session.start() { self.end(.failure(PlanIssue.callback)) }
                            } catch { self.end(.failure(error)) }
                        }
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in
                        guard let self, !self.finished, self.connections.count < 8,
                              case let .hostPort(host,_) = connection.endpoint,
                              case let .ipv4(ip) = host, ip == .loopback else { connection.cancel(); return }
                        self.connections[ObjectIdentifier(connection)] = connection
                        connection.start(queue:.main)
                        self.receive(connection,Data())
                    }
                }
                listener.start(queue:.main)
                timeout = Task { [weak self] in
                    try? await Task.sleep(for:.seconds(300))
                    if !Task.isCancelled { self?.end(.failure(PlanIssue.callback)) }
                }
            }
        } onCancel: {
            Task { @MainActor in self.end(.failure(CancellationError())) }
        }
    }
    private func receive(_ connection:NWConnection, _ partial:Data) {
        connection.receive(minimumIncompleteLength:1, maximumLength:16384) { [weak self] data,_,done,error in
            Task { @MainActor in
                guard let self, !self.finished, let attempt = self.attempt else { connection.cancel(); return }
                let all = partial + (data ?? Data())
                guard error == nil, all.count <= 32768 else { self.close(connection); return }
                guard let end = all.range(of:Data("\r\n\r\n".utf8)) else {
                    if done { self.close(connection) } else { self.receive(connection,all) }
                    return
                }
                let lines = String(decoding:all[..<end.lowerBound],as:UTF8.self).components(separatedBy:"\r\n")
                let parts = (lines.first ?? "").split(separator:" ")
                let host = "host: 127.0.0.1:" + String(self.listener?.port?.rawValue ?? 0)
                let hosts = lines.dropFirst().map { $0.lowercased() }.filter { $0.hasPrefix("host:") }
                guard parts.count == 3, parts[0] == "GET", hosts == [host] else {
                    self.close(connection); return
                }
                do {
                    let paired = try attempt.callback(String(parts[1]))
                    let result = Result(client:paired.client, code:paired.code, attempt:attempt)
                    let page = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\nReturn to Buddy Notes to finish signing in."
                    connection.send(content:Data(page.utf8),completion:.contentProcessed { [weak self] _ in
                        Task { @MainActor in self?.end(.success(result)) }
                    })
                } catch PlanIssue.callback {
                    // Fail immediately on an invalid response to this attempt.
                    // Only unrelated requests (e.g. favicon) keep waiting.
                    let target = String(parts[1])
                    let query = URLComponents(string:target)?.queryItems ?? []
                    if target.hasPrefix("/auth/callback?"), query.contains(where:{ $0.name == "state" && $0.value == attempt.state }) {
                        self.end(.failure(PlanIssue.callback))
                    } else {
                        self.close(connection)
                    }
                } catch { self.end(.failure(error)) }
            }
        }
    }
    private func close(_ connection:NWConnection) {
        connection.cancel()
        connections.removeValue(forKey:ObjectIdentifier(connection))
    }
    private func end(_ result:Swift.Result<Result,Error>) {
        guard !finished else { return }
        finished = true
        timeout?.cancel()
        timeout = nil
        listener?.cancel()
        listener = nil
        for connection in connections.values { connection.cancel() }
        connections.removeAll()
        attempt = nil
        browser?.cancel()
        browser = nil
        continuation?.resume(with:result)
        continuation = nil
    }
}

struct PlanConnectView: View {
    @ObservedObject var account = ChatGPTAccount.shared
    @Environment(\.dismiss) private var dismiss
    var body:some View {
        List {
            if let current = account.current {
                Section {
                    Label(current.email ?? "ChatGPT account",systemImage:"person.crop.circle")
                    if !account.models.isEmpty {
                        Picker("Model",selection:Binding(get:{ account.selected },set:account.selectModel)) {
                            ForEach(account.models) { model in Text(model.label).tag(model.id) }
                        }
                    } else {
                        Button("Refresh models") { Task { await account.refreshModels() } }
                    }
                    Link("Manage usage",destination:PlanFlow.usage)
                } header: { Text("Using ChatGPT plan") } footer: {
                    Text("Ask Buddy sends your question and relevant meeting text to OpenAI. Recordings and automatic notes run on your iPhone.")
                }
            }
            Section {
                if account.busy {
                    ProgressView().frame(maxWidth:.infinity)
                } else {
                    ForEach(account.profiles.filter { $0.client != account.current?.client }) { profile in
                        Button {
                            Task {
                                if account.connected(profile.id) { await account.use(profile) }
                                else { await account.signIn(previous:profile) }
                            }
                        } label: {
                            Label(profile.email ?? "Saved ChatGPT account",systemImage:"person.circle")
                        }
                    }
                    Button {
                        Task { await account.signIn() }
                    } label: {
                        Text("Continue with ChatGPT").font(.body.weight(.semibold))
                            .frame(maxWidth:.infinity,minHeight:48)
                            .foregroundStyle(.black).background(.white,in:Capsule())
                    }
                    .accessibilityIdentifier("plan.signin")
                    .buttonStyle(.plain).listRowBackground(Color.clear).listRowInsets(EdgeInsets())
                    if let user = account.current {
                        Button("Reconnect account") { Task { await account.signIn(previous:user) } }
                        Button("Sign out",role:.destructive) { Task { await account.signOut() } }
                    }
                }
            } header: { Text(account.current == nil ? "Use your ChatGPT plan" : "Accounts") }
            footer: {
                if account.current == nil {
                    Text("Use your ChatGPT plan or available credits for eligible Ask Buddy questions. Sign-in is optional. Buddy doesn’t read your ChatGPT conversations.")
                }
            }
            if let issue = account.problem {
                Section {
                    Text(issue).font(.callout)
                    Link("Manage usage",destination:PlanFlow.usage)
                }
            }
        }
        .disabled(account.busy)
        .navigationTitle("ChatGPT").navigationBarTitleDisplayMode(.inline)
        .task { if account.current != nil && account.models.isEmpty { await account.refreshModels() } }
        .alert("You’re using your ChatGPT plan",isPresented:$account.welcome) {
            Button("Got it") { account.acknowledge() }
        } message: {
            Text("Eligible Ask Buddy requests use your ChatGPT plan. You can manage usage in ChatGPT settings.")
        }
        .tint(.primary).preferredColorScheme(.dark)
    }
}
#endif
