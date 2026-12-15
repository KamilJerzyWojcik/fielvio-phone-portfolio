import Foundation

struct CallContext: Codable, Equatable, Identifiable {
    static let nameLimit = 80
    static let notesLimit = 800

    var id = UUID()
    var name = ""
    var notes = ""

    var exceedsLimits: Bool {
        name.unicodeScalars.count > Self.nameLimit || notes.unicodeScalars.count > Self.notesLimit
    }

    func validated() -> Self? {
        var result = self
        result.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        result.notes = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.name.isEmpty, !result.notes.isEmpty, !exceedsLimits else { return nil }
        return result
    }
}
