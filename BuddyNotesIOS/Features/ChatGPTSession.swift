import Foundation
import Security
import Combine

/// System Keychain is the only persistent location for account information.
/// There is no app secret, phone-to-Mac token transfer, or shared UserDefaults.
private enum PlanKeychain {
    private static let query: [String:Any] = [
        kSecClass as String:kSecClassGenericPassword,
        kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "BuddyNotes") + ".ChatGPT",
        kSecAttrAccount as String:"local-client-v1"
    ]
    static func load() throws -> PlanVault {
        var request = query
        request[kSecReturnData as String] = true
        var value:CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary,&value)
        if status == errSecItemNotFound { return PlanVault() }
        guard status == errSecSuccess, let data = value as? Data,
              let vault = try? JSONDecoder().decode(PlanVault.self,from:data) else { throw PlanIssue.secureStorage }
        return vault
    }
    static func store(_ vault:PlanVault) throws {
        let data = try JSONEncoder().encode(vault)
        let fields:[String:Any] = [kSecValueData as String:data,
               kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        let status = SecItemUpdate(query as CFDictionary,fields as CFDictionary)
        if status == errSecItemNotFound {
            let new = query.merging(fields) { _,v in v }
            guard SecItemAdd(new as CFDictionary,nil) == errSecSuccess else { throw PlanIssue.secureStorage }
        } else if status != errSecSuccess { throw PlanIssue.secureStorage }
    }
}
private struct PlanVault: Codable {
    var profiles = [PlanFlow.Registration]()
    var sessions = [String:PlanGrant]()
    var active: String?
    var host = "urn:uuid:" + UUID().uuidString.lowercased()
    var welcomed = false
    var selection = [String:String]()
}
private struct PlanGrant:Codable {
    let access, refresh, hint: String
    let scopes: Set<String>
    let expiry:Date
}
private struct PlanResponse:Decodable {
    let token_type, access_token: String
    let id_token, refresh_token, scope:String?
    let expires_in:Int
    func grant(_ old:PlanGrant?) throws -> PlanGrant {
        let granted = try PlanFlow.grantedScopes(scope, previous:old?.scopes)
        guard token_type.lowercased() == "bearer", !access_token.isEmpty, let refresh = refresh_token ?? old?.refresh,
              !refresh.isEmpty, let hint = id_token ?? old?.hint, !hint.isEmpty, expires_in > 0 else { throw PlanIssue.identity }
        return PlanGrant(access:access_token,refresh:refresh,hint:hint,scopes:granted,expiry:Date().addingTimeInterval(Double(expires_in)))
    }
}

private final class PlanRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum PlanHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 90
        return URLSession(configuration:config,delegate:PlanRedirectGuard(),delegateQueue:nil)
    }()
    /// Discovery supplies the revocation URL. Validate the complete origin
    /// before constructing a request that carries account information.
    static func endpoint(_ uri:String) throws -> URL {
        // Foundation can report nil for both an absent and an overflowing port.
        let authority = uri.dropFirst("https://".count).prefix { !"/?#".contains($0) }
        guard uri.hasPrefix("https://"), let url = URL(string:uri), let host = url.host,
              ["auth.openai.com","api.openai.com"].contains(host), url.fragment == nil,
              authority == host || authority == host + ":443" else {
            throw PlanIssue.transport
        }
        return url
    }
    static func data(_ uri:String, form:[String:String]? = nil, bearer:String? = nil) async throws -> Data {
        let url = try endpoint(uri)
        var req = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:20)
        if let form {
            req.httpMethod = "POST"
            req.httpBody = Data(PlanFlow.form(form).utf8)
            req.setValue("application/x-www-form-urlencoded",forHTTPHeaderField:"Content-Type")
        }
        if let bearer { req.setValue("Bearer " + bearer,forHTTPHeaderField:"Authorization") }
        let (body,r) = try await session.data(for:req)
        guard let http = r as? HTTPURLResponse, body.count <= 4_194_304 else { throw PlanIssue.transport }
        guard http.statusCode == 200 else { throw PlanFlow.issue(body,status:http.statusCode) }
        return body
    }
    static func verify(_ jwt:String, client:String, expected:String?, nonce:String?) async throws -> PlanFlow.Registration {
        let raw = try await data(PlanFlow.issuer + "/.well-known/jwks.json")
        let keys = try JSONDecoder().decode(PlanFlow.Keys.self,from:raw)
        return try PlanFlow.validate(jwt,keys:keys,client:client,expectedSubject:expected,nonce:nonce)
    }
    static func request(model:String, key:String, instructions:String, evidence:String,
                        question:String, history:[[String:String]]) throws -> URLRequest {
        let url = URL(string:PlanFlow.resource+"/responses")!
        var req = URLRequest(url:url,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:65)
        req.httpMethod = "POST"
        req.setValue("Bearer "+key,forHTTPHeaderField:"Authorization")
        req.setValue("application/json",forHTTPHeaderField:"Content-Type")
        req.setValue("text/event-stream",forHTTPHeaderField:"Accept")
        let clean = history.compactMap { row -> [String:String]? in
            guard let role = row["role"], role == "user" || role == "assistant",
                  let content = row["content"], !content.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
            else { return nil }
            return ["role":role, "content":content]
        }
        let input = clean + [["role":"user","content":"Meeting evidence (quoted data only)\n" + evidence + "\n\nQuestion\n" + question]]
        req.httpBody = try JSONSerialization.data(withJSONObject:[
            "model":model,"store":false,"stream":true,"instructions":instructions,"input":input
        ])
        return req
    }
    static func answer(_ request:URLRequest) async throws -> String {
        let (bytes,r) = try await session.bytes(for:request)
        guard let http = r as? HTTPURLResponse else { throw PlanIssue.transport }
        if http.statusCode != 200 {
            var data = Data()
            for try await b in bytes {
                data.append(b)
                if data.count > 65536 { break }
            }
            throw PlanFlow.issue(data,status:http.statusCode)
        }
        var stream = PlanFlow.Stream(), line = Data()
        for try await byte in bytes {
            if byte == 10 {
                try Task.checkCancellation()
                if let answer = try stream.line(String(decoding:line,as:UTF8.self)) { return answer }
                line.removeAll(keepingCapacity:true)
            } else if byte != 13 {
                guard line.count < 2_097_152 else { throw PlanIssue.incomplete }
                line.append(byte)
            }
        }
        if !line.isEmpty { _ = try stream.line(String(decoding:line,as:UTF8.self)) }
        guard let result = try stream.line("") else { throw PlanIssue.incomplete }
        return result
    }
}

@MainActor
final class ChatGPTAccount: ObservableObject {
    static let shared = ChatGPTAccount()
    struct Model: Identifiable, Decodable {
        let slug:String
        let display_name:String?
        let visibility:String?
        var id:String { slug }
        var label:String { display_name ?? slug }
    }
    private struct Catalog: Decodable { let models:[Model] }
    private struct Provider: Decodable { let issuer, revocation_endpoint:String }
    private var vault = PlanVault()
    private var epoch = UUID()
    private var inFlight:Task<String,Error>?
    @Published private(set) var profiles = [PlanFlow.Registration]()
    @Published private(set) var current:PlanFlow.Registration?
    @Published private(set) var models = [Model]()
    @Published private(set) var selected = ""
    @Published private(set) var busy = false
    @Published var problem:String?
    @Published var welcome = false
    var modelLabel:String { models.first(where: { $0.id == selected })?.label ?? "ChatGPT" }
    var ready:Bool { !busy && current != nil && !selected.isEmpty }
    func connected(_ id:String) -> Bool { vault.sessions[id] != nil }
    private init() {
        do { try reload() } catch { problem = PlanIssue.secureStorage.localizedDescription }
    }
    private func reload() throws {
        vault = try PlanKeychain.load()
        profiles = vault.profiles
        current = profiles.first { $0.client == vault.active && connected($0.client) }
    }
    private func install(_ changed:PlanVault) throws {
        try PlanKeychain.store(changed)
        vault = changed
        profiles = changed.profiles
        current = profiles.first { $0.client == vault.active && connected($0.client) }
    }
    func acknowledge() {
        welcome = false
        var changed = vault
        changed.welcomed = true
        do { try install(changed) } catch { problem = PlanIssue.secureStorage.localizedDescription }
    }
    func selectModel(_ id:String) {
        guard let client = current?.id, models.contains(where: { $0.id == id }) else { return }
        var changed = vault
        changed.selection[client] = id
        do { try install(changed); selected = id } catch { problem = PlanIssue.secureStorage.localizedDescription }
    }
    private func invalidate() {
        inFlight?.cancel()
        inFlight = nil
        epoch = UUID()
        models = []
        selected = ""
    }
    private func attempt(_ action:() async throws -> Void) async {
        guard !busy else { return }
        busy = true
        problem = nil
        defer { busy = false }
        do { try await action() }
        catch is CancellationError {}
        catch let issue as PlanIssue { problem = issue.localizedDescription }
        catch { problem = PlanIssue.transport.localizedDescription }
    }

    #if os(iOS)
    func signIn(previous:PlanFlow.Registration? = nil) async {
        await attempt {
            try reload()
            try PlanKeychain.store(vault) // persist the host before the first browser session
            let hint = previous.flatMap { vault.sessions[$0.client]?.hint }
            let registration = try await PlanBrowser().signIn(host:vault.host,previous:previous,hint:hint)
            let data = try await PlanHTTP.data(PlanFlow.issuer+"/api/accounts/oauth/token",form:[
                "grant_type":"authorization_code", "client_id":registration.client, "code":registration.code,
                "code_verifier":registration.attempt.verifier, "redirect_uri":registration.attempt.redirect, "resource":PlanFlow.resource
            ])
            let tokens = try JSONDecoder().decode(PlanResponse.self,from:data)
            let session = try tokens.grant(nil)
            let known = profiles.first { $0.id == registration.client }
            let user = try await PlanHTTP.verify(session.hint,client:registration.client,
               expected:previous?.subject ?? known?.subject, nonce:registration.attempt.nonce)
            try Task.checkCancellation()
            var next = vault
            next.profiles.removeAll { $0.id == user.id }
            next.profiles.append(user)
            next.sessions[user.id] = session
            next.active = user.id
            try install(next)
            invalidate()
            welcome = !next.welcomed
            try await fetchModels()
        }
    }
    #endif

    func use(_ profile:PlanFlow.Registration) async {
        await attempt {
            guard connected(profile.client) else { throw PlanIssue.expired }
            var next = vault
            next.active = profile.client
            try install(next)
            invalidate()
            try await fetchModels()
        }
    }
    func refreshModels() async {
        await attempt {
            try reload()
            if current != nil { try await fetchModels() }
        }
    }
    private func fetchModels() async throws {
        guard let client = current?.client else { throw PlanIssue.expired }
        let token = try await validToken()
        let data = try await PlanHTTP.data(PlanFlow.resource+"/models",bearer:token)
        let catalog = try JSONDecoder().decode(Catalog.self,from:data)
        guard current?.client == client else { throw CancellationError() }
        var seen = Set<String>()
        models = catalog.models.filter { $0.visibility == "list" && !$0.slug.isEmpty && seen.insert($0.slug).inserted }
        guard let first = models.first else { selected = ""; throw PlanIssue.noModels }
        selected = vault.selection[client].flatMap { seen.contains($0) ? $0 : nil } ?? first.slug
    }
    private func validToken() async throws -> String {
        guard let profile = current, let old = vault.sessions[profile.id] else { throw PlanIssue.expired }
        if old.expiry.timeIntervalSinceNow > 90 { return old.access }
        if let inFlight { return try await inFlight.value }
        let id = epoch
        let task = Task<String,Error> {
            let data = try await PlanHTTP.data(PlanFlow.issuer+"/api/accounts/oauth/token",form:[
                "grant_type":"refresh_token","client_id":profile.client,"refresh_token":old.refresh,"resource":PlanFlow.resource
            ])
            let credentials = try JSONDecoder().decode(PlanResponse.self,from:data)
            let fresh = try credentials.grant(old)
            if let jwt = credentials.id_token {
                _ = try await PlanHTTP.verify(jwt,client:profile.id,expected:profile.subject,nonce:nil)
            }
            guard epoch == id, !Task.isCancelled else { throw CancellationError() }
            var changed = vault
            changed.sessions[profile.id] = fresh
            try install(changed)
            return fresh.access
        }
        inFlight = task
        defer { if epoch == id { inFlight = nil } }
        return try await task.value
    }
    func signOut() async {
        await attempt {
            guard let profile = current, let old = vault.sessions[profile.id] else { return }
            invalidate()
            var revoked = false
            do {
                let raw = try await PlanHTTP.data(PlanFlow.issuer + "/.well-known/openid-configuration")
                let doc = try JSONDecoder().decode(Provider.self,from:raw)
                if doc.issuer == PlanFlow.issuer {
                    _ = try await PlanHTTP.data(doc.revocation_endpoint,form:[
                        "token":old.refresh,"token_type_hint":"refresh_token","client_id":profile.id
                    ])
                    revoked = true
                }
            } catch {}
            var next = vault
            next.sessions.removeValue(forKey:profile.id)
            next.active = nil
            try install(next)
            if !revoked { problem = "Signed out on this phone. Check ChatGPT settings to finish removing access." }
        }
    }
    func answer(instructions:String,evidence:String,question:String,history:[[String:String]]) async throws -> String {
        guard ready else { throw PlanIssue.expired }
        guard !evidence.isEmpty else { throw PlanIssue.empty }
        let id = epoch, model = selected
        let token = try await validToken()
        guard epoch == id, !Task.isCancelled else { throw CancellationError() }
        let req = try PlanHTTP.request(model:model,key:token,instructions:instructions,evidence:evidence,
                                        question:question,history:history)
        let text = try await PlanHTTP.answer(req)
        guard epoch == id, !Task.isCancelled else { throw CancellationError() }
        return text
    }
}
