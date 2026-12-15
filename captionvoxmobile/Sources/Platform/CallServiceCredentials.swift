import Foundation
import Security

struct CallServiceConfiguration: Codable, Sendable {
    let baseURL: URL
    let accessCode: String
    var fromNumber: String? = nil
    var expiresAt: Date? = nil
    var selectionExpiresAt: Date? = nil

    var isRenewable: Bool { accessCode.hasPrefix("fp2_") }
    var isCurrent: Bool {
        selectionExpiresAt == nil && (expiresAt.map { $0 > Date() } ?? !isRenewable)
    }
    var isSelectable: Bool {
        fromNumber != nil && (selectionExpiresAt.map { $0 > Date() } ?? isCurrent)
    }

    static func isRenewableToken(_ value: String) -> Bool {
        guard value.hasPrefix("fp2_"), value.utf8.count == 47 else { return false }
        return value.utf8.dropFirst(4).allSatisfy {
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }
    }

    fileprivate var canPersist: Bool {
        guard CallServiceEndpoint.validate(baseURL.absoluteString) != nil,
              !accessCode.isEmpty, selectionExpiresAt == nil else { return false }
        guard isRenewable else { return true }
        return Self.isRenewableToken(accessCode) && fromNumber != nil && expiresAt != nil
    }
}

protocol CallConfigurationStorage {
    func load() throws -> CallServiceConfiguration?
    func save(_ configuration: CallServiceConfiguration) throws
    func clear() throws
}

/// A gateway installation credential, separate from the local ChatGPT account.
/// Telnyx's API key never enters the iPhone application.
struct CallServiceCredentials: CallConfigurationStorage {
    var account = "gateway"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "pl.fielvio.phone.calling",
         kSecAttrAccount as String: account]
    }
    func load() throws -> CallServiceConfiguration? {
        var request = query
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw RuntimeFailure(code: "CALLS_KEYCHAIN_READ_FAILED") }
        let configuration = try JSONDecoder().decode(CallServiceConfiguration.self, from: data)
        guard configuration.canPersist else { throw RuntimeFailure(code: "CALLS_CONFIGURATION_INVALID") }
        return configuration
    }
    func save(_ configuration: CallServiceConfiguration) throws {
        guard configuration.canPersist else { throw RuntimeFailure(code: "CALLS_CONFIGURATION_INVALID") }
        let data = try JSONEncoder().encode(configuration)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var insertion = query
            insertion[kSecValueData as String] = data
            insertion[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insertion as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw RuntimeFailure(code: "CALLS_KEYCHAIN_WRITE_FAILED") }
    }

    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw RuntimeFailure(code: "CALLS_KEYCHAIN_DELETE_FAILED")
        }
    }
}
