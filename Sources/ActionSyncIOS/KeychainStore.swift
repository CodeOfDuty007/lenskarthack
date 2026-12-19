// COMPILE-UNVERIFIED — requires iOS signing and a device Keychain test.
#if os(iOS)
import Foundation
import Security

public struct NotionSettings: Codable, Sendable, Equatable {
    public let token: String
    public let dataSourceID: String

    public init(token: String, dataSourceID: String) {
        self.token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        self.dataSourceID = dataSourceID.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// One device-only Keychain value keeps the token and data source consistent
/// across changes. Background flush can read it after the first device unlock.
public struct KeychainStore: Sendable {
    public struct Failure: Error, Sendable {
        public let status: OSStatus
    }

    public init() {}

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "ActionSync.Notion",
         kSecAttrAccount as String: "settings",
         kSecAttrSynchronizable as String: false]
    }

    public func save(_ settings: NotionSettings) throws {
        let attributes: [String: Any] = [
            kSecValueData as String: try JSONEncoder().encode(settings),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            let item = query.merging(attributes) { _, new in new }
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    public func load() throws -> NotionSettings? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw Failure(status: status) }
        guard let data = value as? Data else { throw Failure(status: errSecDecode) }
        return try JSONDecoder().decode(NotionSettings.self, from: data)
    }

    public func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
    }
}
#endif
