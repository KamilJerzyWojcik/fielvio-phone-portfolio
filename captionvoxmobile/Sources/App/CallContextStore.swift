import Foundation
import Combine

@MainActor
final class CallContextStore: ObservableObject {
    private struct Document: Codable {
        let version: Int
        let contexts: [CallContext]
    }

    @Published private(set) var contexts: [CallContext] = []
    @Published private(set) var errorKey: MobileStringKey?
    private let url: URL
    private(set) var isAvailable = false

    init(url: URL = URL.applicationSupportDirectory.appending(path: "CaptionVox/call-contexts.json")) {
        self.url = url
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let data = try Data(contentsOf: url)
                let document = try JSONDecoder().decode(Document.self, from: data)
                let validated = document.contexts.compactMap { $0.validated() }
                guard document.version == 1, validated.count == document.contexts.count,
                      Set(validated.map(\.id)).count == validated.count else {
                    errorKey = .callsContextLoadFailed
                    return
                }
                contexts = validated
            }
            isAvailable = true
        } catch { errorKey = .callsContextLoadFailed }
    }

    func context(with id: UUID?) -> CallContext? {
        guard let id else { return nil }
        return contexts.first { $0.id == id }
    }

    func save(_ draft: CallContext) -> Bool {
        guard let context = draft.validated() else { return false }
        var next = contexts
        if let index = next.firstIndex(where: { $0.id == context.id }) { next[index] = context }
        else { next.append(context) }
        next.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return write(next)
    }

    func delete(_ id: UUID) -> Bool {
        write(contexts.filter { $0.id != id })
    }

    private func write(_ next: [CallContext]) -> Bool {
        guard isAvailable else { return false }
        do {
            let data = try JSONEncoder().encode(Document(version: 1, contexts: next))
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            contexts = next
            errorKey = nil
            return true
        } catch {
            errorKey = .callsContextSaveFailed
            return false
        }
    }
}
