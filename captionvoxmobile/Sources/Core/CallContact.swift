import Foundation

enum CallContactError: Error, Equatable {
    case invalidNumber
    case invalidLanguages
    case incompatibleStorage
}

struct CallContact: Codable, Identifiable, Equatable {
    var id = UUID()
    var firstName = ""
    var lastName = ""
    var company = ""
    var phoneNumber = ""
    var sourceLanguage = "en"
    var targetLanguage = "pl"

    var displayName: String {
        let name = [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
        return !name.isEmpty ? name : !company.isEmpty ? company : phoneNumber
    }

    func validated(allowedLanguageCodes: Set<String>) throws -> CallContact {
        guard let phone = CallPhoneNumber.normalized(phoneNumber) else { throw CallContactError.invalidNumber }
        guard sourceLanguage != targetLanguage, allowedLanguageCodes.contains(sourceLanguage),
              allowedLanguageCodes.contains(targetLanguage) else { throw CallContactError.invalidLanguages }
        var copy = self
        copy.firstName = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.lastName = lastName.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.company = company.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.phoneNumber = phone
        return copy
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        func searchable(_ value: String) -> String {
            (value.applyingTransform(StringTransform("Latin-ASCII"), reverse: false) ?? value)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        }
        let needle = searchable(trimmed)
        if [firstName, lastName, company, displayName, phoneNumber].contains(where: {
            searchable($0).contains(needle)
        }) { return true }
        let phoneQuery = trimmed.filter { $0.isASCII && $0.isNumber }
        let containsOnlyPhone = trimmed.allSatisfy { $0.isWhitespace || $0.isNumber || "+()- .".contains($0) }
        return containsOnlyPhone && !phoneQuery.isEmpty && phoneNumber.contains(phoneQuery)
    }
}
