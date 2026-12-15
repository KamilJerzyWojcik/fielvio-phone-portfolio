import Foundation
import CryptoKit

struct LanguageRegistry: Decodable {
    struct Language: Decodable, Identifiable { let code: String; let nativeName: String; var id: String { code } }
    let translationAnchor: String
    let languages: [Language]
}
struct PromptCatalog: Decodable {
    struct Defaults: Decodable { let model: String; let voice: String; let voiceStyle: String }
    struct Input: Decodable { let sampleRate: Int; let frameMs: Int; let maximumInputSeconds: Double; let maximumInputAgeSeconds: Double }
    struct Spec: Decodable {
        let mode: String; let sourceLanguage: String; let targetLanguage: String?; let voiceStyle: String
        let prompt: String; let baseInstructions: String
        let initialItems: [JSONValue]; let configuration: [String: JSONValue]
    }
    private struct TopicContext: Decodable {
        let absent: String
        let beforeJSON: String
        let afterJSON: String
    }
    let defaults: Defaults; let input: Input; let specs: [Spec]
    private let topicContext: TopicContext

    func spec(source: String, target: String, callContext: CallContext? = nil) throws -> Spec {
        guard let result = specs.first(where: { $0.mode == "lector" && $0.sourceLanguage == source && $0.targetLanguage == target && $0.voiceStyle == defaults.voiceStyle }) else { throw MobileFailure.unsupportedPair }
        guard let callContext else { return result }
        guard let context = callContext.validated(), let slot = result.prompt.range(of: topicContext.absent) else {
            throw RuntimeFailure(code: "CALL_CONTEXT_INVALID")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let json = try encoder.encode(["description": context.notes])
        let topic = topicContext.beforeJSON + String(decoding: json, as: UTF8.self) + topicContext.afterJSON
        let prompt = result.prompt.replacingCharacters(in: slot, with: topic)
        var configuration = result.configuration
        configuration["promptSha256"] = .string(Self.sha256(Data(prompt.utf8)))
        configuration["contextSha256"] = .string(Self.sha256(json))
        return Spec(mode: result.mode, sourceLanguage: result.sourceLanguage, targetLanguage: result.targetLanguage,
                    voiceStyle: result.voiceStyle, prompt: prompt, baseInstructions: result.baseInstructions,
                    initialItems: result.initialItems, configuration: configuration)
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }
}
enum MobileResources {
    static func read<T: Decodable>(_ name: String, as: T.Type) throws -> T {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "Generated") else { throw RuntimeFailure(code: "RESOURCE_MISSING") }
        return try JSONDecoder().decode(T.self, from: Data(contentsOf: url))
    }
}
