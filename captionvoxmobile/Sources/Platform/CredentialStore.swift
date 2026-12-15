import Foundation
import Security

struct ChatGPTCredentials: Codable, Sendable {
    let accessToken: String
    let refreshToken: String
    let idToken: String?
    let accountID: String
    let savedAt: Date
}
struct CredentialStore {
    private let service = "pl.fielvio.phone.chatgpt"
    private let account = "phone"
    private var query: [String: Any] { [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account] }
    func load() throws -> ChatGPTCredentials? {
        var request = query; request[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data else { throw RuntimeFailure(code: "KEYCHAIN_READ_FAILED_\(status)") }
        return try JSONDecoder().decode(ChatGPTCredentials.self, from: data)
    }
    func save(_ credentials: ChatGPTCredentials) throws {
        let data = try JSONEncoder().encode(credentials)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var insert = query
            insert[kSecValueData as String] = data
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw RuntimeFailure(code: "KEYCHAIN_WRITE_FAILED_\(status)") }
    }
    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RuntimeFailure(code: "KEYCHAIN_DELETE_FAILED_\(status)") }
    }
}
