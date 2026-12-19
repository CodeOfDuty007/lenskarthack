// COMPILE-UNVERIFIED — iOS 17+. Use one destination for the outbox.
#if os(iOS)
import Foundation
import ActionSync
import Security

/// A redirect must never forward checklist content or credentials to another endpoint.
private final class NoNotionRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor NotionDestination: ActionDestination {
    public nonisolated let kind = ActionDestinationKind.notion
    private let store: KeychainStore
    private let session: URLSession
    // Cache only the schema identity. Read the current token per delivery.
    private var validatedSourceID: String?
    private var sending = false
    private var waiting = [CheckedContinuation<Void, Never>]()
    private var nextRequest = ContinuousClock.now
    private var limitedUntil: Date?

    public init(store: KeychainStore = KeychainStore()) {
        self.store = store
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        session = URLSession(configuration: config, delegate: NoNotionRedirects(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    public func deliver(_ operation: OutboxOperation, item: ActionItem) async -> DeliveryResult {
        if operation == .upsert && (item.needsReview || item.superseded || item.deletedAt != nil) {
            return .failed(reason: "Review this action before syncing.")
        }
        let receipt = item.receipts[.notion]
        if operation == .delete && receipt == nil { return .delivered(receipt: nil) }
        if let receipt, !Self.validID(receipt) { return .failed(reason: "Invalid Notion page ID.") }

        // Awaiting URLSession re-enters the actor. Serialize complete deliveries
        // so a burst of writes cannot duplicate schema checks or bypass pacing.
        if sending {
            await withCheckedContinuation { waiting.append($0) }
        }
        sending = true
        defer {
            if waiting.isEmpty { sending = false }
            else { waiting.removeFirst().resume() }
        }
        do {
            try Task.checkCancellation()
            guard let settings = try store.load(), !settings.token.isEmpty,
                  settings.token.utf8.allSatisfy({ (33...126).contains($0) }) else {
                validatedSourceID = nil
                return .failed(reason: "Set the Notion access token in settings.")
            }
            guard Self.validID(settings.dataSourceID) else {
                return .failed(reason: "Set a valid Notion data source ID in settings.")
            }
            // Removing a previously synced page should work even if columns changed.
            if operation == .upsert && validatedSourceID != settings.dataSourceID {
                let schema = try await request("GET", "data_sources/" + settings.dataSourceID, settings)
                let invalid = try NotionPagePayload.invalidProperties(in: schema)
                if !invalid.isEmpty {
                    return .failed(reason: "Missing or incorrectly typed Notion properties: " +
                                   invalid.joined(separator: ", "))
                }
                validatedSourceID = settings.dataSourceID
            }

            let path = receipt.map { "pages/" + $0 } ?? "pages"
            let payload: NotionPagePayload
            if operation == .delete { payload = .archive }
            else if receipt != nil { payload = .update(item: item) }
            else { payload = .create(item: item, dataSourceID: settings.dataSourceID) }
            let response = try await request(receipt == nil ? "POST" : "PATCH", path, settings,
                                             body: JSONEncoder().encode(payload))
            if operation == .delete { return .delivered(receipt: nil) }
            if let receipt { return .delivered(receipt: receipt) }
            struct Page: Decodable { let id: String }
            guard let page = try? JSONDecoder().decode(Page.self, from: response), Self.validID(page.id) else {
                // A successful POST may already have created the page.
                return .failed(reason: "Check Notion before retrying. No valid page ID was returned.")
            }
            return .delivered(receipt: page.id)
        } catch let error as ResponseError {
            return error.result
        } catch let error as KeychainStore.Failure {
            if error.status == errSecInteractionNotAllowed || error.status == errSecNotAvailable {
                return .retry(after: nil, reason: "Unlock the device to access Notion settings.")
            }
            return .failed(reason: "Could not read Notion settings from Keychain.")
        } catch is CancellationError {
            return .retry(after: nil, reason: "Notion sync interrupted.")
        } catch {
            return .failed(reason: "Check Notion settings and data source schema.")
        }
    }

    private struct ResponseError: Error {
        let result: DeliveryResult
        init(_ result: DeliveryResult) { self.result = result }
    }

    private func request(_ method: String, _ path: String, _ settings: NotionSettings,
                         body: Data? = nil) async throws -> Data {
        guard let url = URL(string: "https://api.notion.com/v1/" + path) else {
            throw ResponseError(.failed(reason: "Invalid Notion endpoint."))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer " + settings.token, forHTTPHeaderField: "Authorization")
        request.setValue("2026-12-01", forHTTPHeaderField: "Notion-Version")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        if let until = limitedUntil, until.timeIntervalSinceNow > 0 {
            throw ResponseError(.retry(after: until.timeIntervalSinceNow, reason: "Notion rate limit."))
        }
        try await Task.sleep(until: nextRequest, tolerance: .zero, clock: .continuous)
        try Task.checkCancellation()
        nextRequest = .now.advanced(by: .milliseconds(340))
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ResponseError(.retry(after: nil, reason: "Could not reach Notion."))
        }
        guard let status = response as? HTTPURLResponse else {
            throw ResponseError(.retry(after: nil, reason: "Invalid Notion response."))
        }
        switch status.statusCode {
        case 200...299: return data
        case 429:
            let delay = Self.retryDelay(status.value(forHTTPHeaderField: "Retry-After"))
            limitedUntil = Date().addingTimeInterval(delay ?? 1)
            throw ResponseError(.retry(after: delay, reason: "Notion rate limit."))
        case 500...599:
            throw ResponseError(.retry(after: nil, reason: "Notion service unavailable."))
        default:
            validatedSourceID = nil
            throw ResponseError(.failed(reason: "Notion request rejected (HTTP \(status.statusCode))."))
        }
    }

    private static func retryDelay(_ header: String?) -> TimeInterval? {
        guard let header else { return nil }
        if let seconds = TimeInterval(header), seconds.isFinite, seconds >= 0 { return seconds }
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 0)
        format.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return format.date(from: header).map { max(0, $0.timeIntervalSinceNow) }
    }

    private static func validID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil || (value.utf8.count == 32 && value.allSatisfy(\.isHexDigit))
    }
}
#endif
