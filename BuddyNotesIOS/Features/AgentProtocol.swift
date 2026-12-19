import Foundation
import Security
import CryptoKit

/// Phone-facing protocol. An OAuth consumer such as a personal agent never
/// receives the device credential, a voice vector or an audio file.
enum AgentProtocol {
    struct Pairing: Decodable, Identifiable {
        let server, code:String
        var id: String { server }
        var origin: URL? { AgentProtocol.origin(server) }
        var valid: Bool { origin != nil && !code.isEmpty && code.utf8.count <= 512 && !code.contains(where: \.isWhitespace) }
        static func parse(_ url:URL) -> Self? {
            guard url.scheme == "buddynotes", url.host == "connect", url.path.isEmpty, url.fragment == nil,
                  url.user == nil, url.password == nil, url.port == nil, url.absoluteString.hasPrefix("buddynotes://connect?"),
                  let components = URLComponents(url:url,resolvingAgainstBaseURL:false),
                  let items = components.queryItems, items.count == 2,
                  let server = items.first(where: { $0.name == "server" })?.value,
                  let code = items.first(where: { $0.name == "code" })?.value else { return nil }
            let config = Pairing(server:server,code:code)
            return config.valid ? config : nil
        }
    }
    struct Connection: Codable {
        let origin:URL
        let token:String
        var version = 0
    }
    struct Paired:Decodable { let deviceToken:String }
    struct Client: Codable, Identifiable, Equatable {
        let id, name:String
        let scopes:[String]
    }
    struct Change: Codable {
        let meetingId,actionId,status:String
        let expectedVersion,version:Int
    }
    struct Response:Decodable {
        let clients:[Client]
        let revision:Int
        let updates:[Change]?
    }
    struct AccessCode:Decodable { let code:String; let expiresIn:Int }
    struct Confirmation:Decodable { let ok:Bool }
    struct Library: Sendable {
        let data:Data
        let count:Int
    }
    enum Issue:LocalizedError {
        case invalid, expired, conflict, busy, unavailable, connection, record, storage, oversized
        var errorDescription:String? {
            switch self {
            case .invalid: return "Check the server address and pairing code."
            case .expired: return "Access expired. Use a new pairing code to reconnect."
            case .conflict: return "A task changed in two places. Review the task on your phone before resolving the conflict."
            case .busy: return "Please try again shortly."
            case .unavailable: return "The connector is unavailable. Check its address and try again."
            case .connection: return "Can’t reach the connector. Your notes are saved here. Sync will retry when Buddy Notes is open."
            case .record: return "Some meetings could not be read. Unlock the phone and sync again."
            case .storage: return "Couldn’t access the saved connection. Unlock the phone and try again."
            case .oversized: return "Your library exceeds the connector’s size limit. Newer changes are still on your phone."
            }
        }
    }
    /// Keep a Funnel listener distinct from any other service on the same Mac.
    /// Reconstruct the authority from validated parts, including a nondefault port.
    static func origin(_ raw:String) -> URL? {
        guard raw.utf8.count <= 512, raw.hasPrefix("https://"),
              raw.utf8.allSatisfy({ $0 > 32 && $0 < 127 }), !raw.contains("%"),
              let parts = URLComponents(string:raw), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, host.utf8.count <= 253,
              parts.user == nil, parts.password == nil,
              [443, 8443, 10000].contains(parts.port ?? 443),
              parts.query == nil, parts.fragment == nil, parts.path == "" || parts.path == "/",
              host.split(separator:".", omittingEmptySubsequences:false).allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
              }) else { return nil }
        let explicit = parts.port.map { ":\($0)" } ?? ""
        guard raw == "https://\(host)\(explicit)\(parts.path)" else { return nil }
        let port = parts.port == 443 ? "" : explicit
        return URL(string:"https://\(host.lowercased())\(port)")
    }
    static func project(records:[ReviewRecord], states:[String:BetaExchange.State]) throws -> Library {
        guard records.count <= 2000 else { throw Issue.oversized }
        var report = MeetingProjection.Report()
        let meetings = try records.map { record in
            try Task.checkCancellation()
            return try MeetingProjection.meeting(record,report:&report) { hit in
                states[BetaExchange.actionID(hit)] ?? ("unavailable",0)
            }
        }
        let data = try JSONEncoder().encode(BetaExchange.Snapshot(meetings:meetings))
        guard data.count <= 64*1024*1024 else { throw Issue.oversized }
        return Library(data:data,count:meetings.count)
    }
    static func plan(_ changes:[Change], hits:[MeetingSearchHit],
                     state:(MeetingSearchHit)->BetaExchange.State) throws -> [BetaExchange.Update] {
        guard changes.count <= 10_000 else { throw Issue.oversized }
        let rows = try changes.enumerated().map { index, change -> BetaExchange.Change in
            guard (1..<BetaExchange.maxVersion).contains(change.expectedVersion),
                  change.version == change.expectedVersion+1, BetaExchange.statuses[change.status] != nil,
                  UUID(uuidString:change.meetingId) != nil, change.actionId.utf8.count <= 256 else { throw Issue.invalid }
            return BetaExchange.Change(sequence:index+1,expectedVersion:change.expectedVersion,version:change.version,
                meetingId:change.meetingId,actionId:change.actionId,status:change.status,changedAt:"")
        }
        let feed = BetaExchange.Feed(schemaVersion:1,changes:rows,nextSince:rows.count)
        return try BetaExchange.plan(feed,hits:hits,state:state)
    }
    static func readConnection() throws -> Connection? {
        var q = query
        q[kSecReturnData as String] = true
        var result:CFTypeRef?
        let code = SecItemCopyMatching(q as CFDictionary,&result)
        if code == errSecItemNotFound { return nil }
        guard code == errSecSuccess, let data = result as? Data,
              let link = try? JSONDecoder().decode(Connection.self,from:data),
              origin(link.origin.absoluteString) != nil, !link.token.isEmpty else { throw Issue.storage }
        return link
    }
    private static var query:[String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "BuddyNotes") + ".MCP",
         kSecAttrAccount as String:"phone-v1"]
    }
    static func save(_ value:Connection?) throws {
        if let value {
            let fields:[String:Any] = [kSecValueData as String:try JSONEncoder().encode(value),
                kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
            let result = SecItemUpdate(query as CFDictionary, fields as CFDictionary)
            if result == errSecItemNotFound {
                guard SecItemAdd(query.merging(fields){ _,v in v } as CFDictionary,nil) == errSecSuccess else { throw Issue.storage }
            } else if result != errSecSuccess { throw Issue.storage }
        } else {
            let result = SecItemDelete(query as CFDictionary)
            guard result == errSecSuccess || result == errSecItemNotFound else { throw Issue.storage }
        }
    }
    final class NoRedirect:NSObject, URLSessionTaskDelegate {
        func urlSession(_ session:URLSession, task:URLSessionTask, willPerformHTTPRedirection response:HTTPURLResponse,
                        newRequest request:URLRequest, completionHandler:@escaping (URLRequest?)->Void) { completionHandler(nil) }
    }
    static let session:URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 50
        return URLSession(configuration:config,delegate:NoRedirect(),delegateQueue:nil)
    }()
    static func call<T:Decodable>(_ path:String, at url:URL, token:String? = nil, body:Data? = nil,
                                  version:Int? = nil, preferPhone:Bool = false) async throws -> T {
        guard origin(url.absoluteString) == url else { throw Issue.invalid }
        var r = URLRequest(url:url.appendingPathComponent("v1").appendingPathComponent(path),timeoutInterval:25)
        r.httpMethod = body == nil ? "GET" : "POST"
        r.httpBody = body
        if body != nil { r.setValue("application/json", forHTTPHeaderField:"Content-Type") }
        if let token { r.setValue("Bearer "+token,forHTTPHeaderField:"Authorization") }
        if let version { r.setValue(String(version),forHTTPHeaderField:"X-Buddy-Snapshot-Version") }
        if preferPhone { r.setValue("prefer-phone",forHTTPHeaderField:"X-Buddy-Conflict") }
        let (data,response) = try await session.data(for:r)
        guard data.count <= 4*1024*1024, let http = response as? HTTPURLResponse else { throw Issue.unavailable }
        switch http.statusCode {
        case 200...299:
            guard let reply = try? JSONDecoder().decode(T.self,from:data) else { throw Issue.unavailable }
            return reply
        case 400: throw Issue.invalid
        case 401,403: throw Issue.expired
        case 409: throw Issue.conflict
        case 413: throw Issue.oversized
        case 429: throw Issue.busy
        default: throw Issue.unavailable
        }
    }
}
