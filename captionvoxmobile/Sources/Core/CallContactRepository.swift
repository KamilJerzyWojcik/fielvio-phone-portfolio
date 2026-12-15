import Foundation

/// One atomic, local file. Failed reads never become an empty writable database.
struct CallContactRepository {
    private struct Document: Codable {
        let version: Int
        let contacts: [CallContact]
    }
    let url: URL
    let allowedLanguageCodes: Set<String>
    private(set) var contacts: [CallContact]

    init(url: URL, allowedLanguageCodes: Set<String>) throws {
        self.url = url; self.allowedLanguageCodes = allowedLanguageCodes
        if FileManager.default.fileExists(atPath: url.path) {
            let document = try JSONDecoder().decode(Document.self, from: Data(contentsOf: url))
            guard document.version == 1, Set(document.contacts.map(\.id)).count == document.contacts.count else {
                throw CallContactError.incompatibleStorage
            }
            contacts = try document.contacts.map { try $0.validated(allowedLanguageCodes: allowedLanguageCodes) }
        } else { contacts = [] }
    }

    mutating func save(_ contact: CallContact) throws {
        let validated = try contact.validated(allowedLanguageCodes: allowedLanguageCodes)
        var next = contacts
        if let index = next.firstIndex(where: { $0.id == validated.id }) { next[index] = validated }
        else { next.append(validated) }
        next.sort { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(Document(version: 1, contacts: next))
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        contacts = next
    }
}
