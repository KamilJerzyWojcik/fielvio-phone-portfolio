import Foundation

/// Shared JSON boundary for native envelopes and their data-channel payloads.
enum LiveControlEventDecoder {
    enum Source { case nativeEnvelope, dataChannel }

    static func decode(_ raw: String, source: Source) throws -> [String: JSONValue] {
        let failure = RuntimeFailure(code: source == .nativeEnvelope ? "RTC_NATIVE_EVENT_INVALID" : "RTC_EVENT_INVALID")
        do {
            let value = try JSONDecoder().decode([String: JSONValue].self, from: Data(raw.utf8))
            // Preserve the consumers' existing precedence, including event fallback
            // when type is absent or not a string. Unknown valid kinds stay intact.
            guard let kind = value["type"]?.string ?? value["event"]?.string, !kind.isEmpty else { throw failure }
            return value
        } catch {
            // Decoder details can contain provider payloads. Only this fixed code
            // crosses the boundary, never the input or the underlying error.
            throw failure
        }
    }
}
