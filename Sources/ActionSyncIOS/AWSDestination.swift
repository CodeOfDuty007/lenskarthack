// COMPILE-UNVERIFIED — requires the iOS SDK, Keychain and a deployed test stack.
#if os(iOS)
import Foundation
import Security
import ActionSync

// TODO(C3): switch to the shared Payloads.swift mapper once available. Keep
// this wire schema in sync with the Lambda allowlist. Never encode ActionItem.
private struct Batch: Encodable {
    struct Mutation: Encodable {
        let operation: OutboxOperation
        let meetingId: String
        let itemId: String
        let updatedAt: Int64
        let kind: ActionKind?
        let text: String?
        let done: Bool?
    }

    let items: [Mutation]

    init(_ operation: OutboxOperation, _ item: ActionItem) {
        let live = operation == .upsert
        items = [Mutation(operation: operation, meetingId: item.meetingID, itemId: item.id,
                          updatedAt: item.syncVersion, kind: live ? item.kind : nil,
                          text: live ? item.text : nil, done: live ? item.done : nil)]
    }
}

public enum AWSActionError: Error {
    case configuration, signInRequired, challengeRequired, keychain, invalidResponse
    case temporary(TimeInterval?)
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum Transport {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw AWSActionError.invalidResponse }
        if http.statusCode == 429 || (500...599).contains(http.statusCode) {
            throw AWSActionError.temporary(retryDelay(http))
        }
        return (data, http)
    }

    static func retryDelay(_ response: HTTPURLResponse) -> TimeInterval? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = Double(value), seconds.isFinite, seconds >= 0 { return seconds }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
        return formatter.date(from: value).map { max(0, $0.timeIntervalSinceNow) }
    }
}

public struct AWSDestination: ActionDestination {
    public let kind = ActionDestinationKind.aws
    public typealias TokenProvider = @Sendable () async throws -> String
    private let endpoint: URL
    private let tokenProvider: TokenProvider

    public init(apiBase: URL, tokenProvider: @escaping TokenProvider) throws {
        guard apiBase.scheme?.lowercased() == "https", apiBase.host?.isEmpty == false,
              apiBase.user == nil, apiBase.password == nil, apiBase.query == nil,
              apiBase.fragment == nil else { throw AWSActionError.configuration }
        endpoint = apiBase.appendingPathComponent("items").appendingPathComponent("batch")
        self.tokenProvider = tokenProvider
    }

    private struct Response: Decodable { let versions: [String] }

    public func deliver(_ operation: OutboxOperation, item: ActionItem) async -> DeliveryResult {
        guard operation == .delete || (!item.needsReview && !item.superseded && item.deletedAt == nil) else {
            return .failed(reason: "reviewRequired")
        }
        guard !item.id.isEmpty, item.id.utf8.allSatisfy({ (33...126).contains($0) }) else {
            return .failed(reason: "invalidItemID")
        }
        do {
            try Task.checkCancellation()
            let token = try await tokenProvider()
            guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                return .failed(reason: "signInRequired")
            }
            var request = URLRequest(url: endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue(item.idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
            request.httpBody = try JSONEncoder().encode(Batch(operation, item))
            let (data, response) = try await Transport.send(request)
            guard (200...299).contains(response.statusCode) else {
                return .failed(reason: "http\(response.statusCode)")
            }
            guard let versions = try? JSONDecoder().decode(Response.self, from: data).versions,
                  versions.count == 1, let version = versions.first, Int64(version) != nil else {
                return .failed(reason: "invalidReceipt")
            }
            return .delivered(receipt: version)
        } catch AWSActionError.temporary(let delay) {
            return .retry(after: delay, reason: "serviceUnavailable")
        } catch is URLError {
            return .retry(after: nil, reason: "network")
        } catch is CancellationError {
            return .retry(after: nil, reason: "cancelled")
        } catch AWSActionError.keychain {
            return .retry(after: nil, reason: "keychainUnavailable")
        } catch {
            return .failed(reason: "authenticationOrPayload")
        }
    }
}

/// One instance per account. Use the same account scope for the local outbox.
/// The caller supplies a password only for an explicit interactive sign-in.
public actor CognitoAuth {
    private struct Tokens: Codable {
        let id: String
        let refresh: String
        let expires: Date
    }

    private struct AuthResponse: Decodable {
        struct Result: Decodable {
            let IdToken: String
            let RefreshToken: String?
            let ExpiresIn: Int
        }
        let AuthenticationResult: Result?
        let ChallengeName: String?
    }

    private let endpoint: URL
    private let clientID: String
    private let username: String
    private let service: String
    private var generation = 0

    public init(region: String, clientID: String, username: String) throws {
        guard !region.isEmpty, !clientID.isEmpty, !username.isEmpty,
              region.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }),
              let url = URL(string: "https://cognito-idp.\(region).amazonaws.com/") else {
            throw AWSActionError.configuration
        }
        self.endpoint = url
        self.clientID = clientID
        self.username = username
        self.service = "ActionSync.Cognito.\(region).\(clientID)"
    }

    public func signIn(password: String) async throws {
        generation += 1
        _ = try await authenticate(flow: "USER_PASSWORD_AUTH",
                                   parameters: ["USERNAME": username, "PASSWORD": password])
    }

    public func idToken() async throws -> String {
        guard let tokens = try read() else { throw AWSActionError.signInRequired }
        if tokens.expires.timeIntervalSinceNow > 60 { return tokens.id }
        return try await authenticate(flow: "REFRESH_TOKEN_AUTH",
                                     parameters: ["REFRESH_TOKEN": tokens.refresh])
    }

    public func signOut() throws {
        generation += 1
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw AWSActionError.keychain }
    }

    private func authenticate(flow: String, parameters: [String: String]) async throws -> String {
        let attempt = generation
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-amz-json-1.1", forHTTPHeaderField: "Content-Type")
        request.setValue("AWSCognitoIdentityProviderService.InitiateAuth", forHTTPHeaderField: "X-Amz-Target")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "AuthFlow": flow, "ClientId": clientID, "AuthParameters": parameters
        ])
        let (data, http) = try await Transport.send(request)
        try Task.checkCancellation()
        guard generation == attempt else { throw AWSActionError.signInRequired }
        guard (200...299).contains(http.statusCode) else {
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = json["__type"] as? String, type.hasSuffix("TooManyRequestsException") {
                throw AWSActionError.temporary(Transport.retryDelay(http))
            }
            throw AWSActionError.signInRequired
        }
        let answer = try JSONDecoder().decode(AuthResponse.self, from: data)
        if answer.ChallengeName != nil { throw AWSActionError.challengeRequired }
        guard let result = answer.AuthenticationResult, !result.IdToken.isEmpty, result.ExpiresIn > 0,
              let refresh = result.RefreshToken ?? parameters["REFRESH_TOKEN"], !refresh.isEmpty else {
            throw AWSActionError.invalidResponse
        }
        try store(Tokens(id: result.IdToken, refresh: refresh,
                         expires: Date().addingTimeInterval(TimeInterval(result.ExpiresIn))))
        return result.IdToken
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: username]
    }

    private func read() throws -> Tokens? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var output: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &output)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = output as? Data else { throw AWSActionError.keychain }
        return try JSONDecoder().decode(Tokens.self, from: data)
    }

    private func store(_ tokens: Tokens) throws {
        let values: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(tokens)
        ]
        var status = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            let record = query.merging(values) { _, value in value }
            status = SecItemAdd(record as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw AWSActionError.keychain }
    }
}
#endif
