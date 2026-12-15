import Foundation
import Combine

@MainActor
final class CallContactStore: ObservableObject {
    @Published private(set) var contacts: [CallContact] = []
    @Published private(set) var errorKey: MobileStringKey?
    private var repository: CallContactRepository?

    init(allowedLanguageCodes: Set<String>, url: URL? = nil) {
        do {
            let destination = try url ?? FileManager.default.url(for: .applicationSupportDirectory,
                in: .userDomainMask, appropriateFor: nil, create: true)
                .appendingPathComponent("CaptionVox/contacts.json")
            let repository = try CallContactRepository(url: destination, allowedLanguageCodes: allowedLanguageCodes)
            self.repository = repository
            contacts = repository.contacts
        } catch { errorKey = .callsContactsLoadFailed }
    }

    @discardableResult
    func save(_ contact: CallContact) -> Bool {
        guard var repository else { return false }
        do {
            try repository.save(contact)
            self.repository = repository
            contacts = repository.contacts
            errorKey = nil
            return true
        } catch CallContactError.invalidNumber { errorKey = .callsInvalidNumber }
        catch CallContactError.invalidLanguages { errorKey = .callsInvalidLanguages }
        catch { errorKey = .callsContactsSaveFailed }
        return false
    }
}
