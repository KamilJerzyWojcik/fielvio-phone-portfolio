import Foundation
import CoreFoundation

/// One owner for connection validation, used by the form, Keychain and transport.
public enum CallServiceEndpoint {
    public static func validate(_ value: String) -> URL? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: trimmed), parts.scheme == "https",
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/",
              let url = parts.url else { return nil }
        return url
    }
}

public enum CallGatewayState: String, Sendable {
    case preparing, ringing, connected, ended
}

public struct CallGatewayProgress: Equatable, Sendable {
    public let state: CallGatewayState
    public let answered: Bool
    public let mediaAvailable: Bool
    public let recoverable: Bool
    public let ending: Bool

    public init(state: CallGatewayState, answered: Bool = false, mediaAvailable: Bool? = nil,
                recoverable: Bool = false, ending: Bool = false) {
        self.state = state
        self.answered = answered || state == .connected
        self.mediaAvailable = !ending && state == .connected && (mediaAvailable ?? true)
        self.recoverable = recoverable
        self.ending = ending
    }
}

public struct CallGatewayEnd: Equatable, Sendable {
    public let confirmed: Bool
    public let reason: String?
    public let failureCode: String?
    public let releaseAfterMs: Int64?
    public let canRelease: Bool

    public init(confirmed: Bool, reason: String? = nil, failureCode: String? = nil,
                releaseAfterMs: Int64? = nil, canRelease: Bool = false) {
        self.confirmed = confirmed
        self.reason = reason
        self.failureCode = failureCode
        self.releaseAfterMs = releaseAfterMs
        self.canRelease = canRelease
    }
}

public enum CallGatewayMessage: Equatable, Sendable {
    case state(CallGatewayState)
    case progress(CallGatewayProgress)
    case audio(Data)
    case failure(String)
    case termination(confirmed: Bool)
    case ended(CallGatewayEnd)
    case reconnecting

    /// Wire audio is signed little-endian PCM16, mono, 24 kHz, at most 200 ms/frame.
    public static func decode(_ data: Data) -> Self? {
        var mediaCounters: CallGatewayMediaCounters?
        return decode(data, mediaCounters: &mediaCounters)
    }

    static func decode(_ data: Data, mediaCounters: inout CallGatewayMediaCounters?) -> Self? {
        guard data.count <= 16_384,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return nil }
        switch type {
        case "state":
            guard let text = object["state"] as? String, let state = CallGatewayState(rawValue: text) else { return nil }
            let recoverable = bool(object["recoverable"]) == true
            if state == .ended {
                mediaCounters = CallGatewayMediaCounters.decode(object["mediaDiagnostics"])
                let confirmed = bool(object["terminationConfirmed"]) == true
                let reason = code(object["endReason"])
                let failure = code(object["failureCode"])
                if recoverable || reason != nil || failure != nil {
                    return .ended(.init(confirmed: confirmed, reason: reason, failureCode: failure,
                                       releaseAfterMs: object["releaseAfterMs"] as? Int64,
                                       canRelease: recoverable && bool(object["canRelease"]) == true))
                }
                return .termination(confirmed: confirmed)
            }
            let answered = bool(object["answered"])
            let media = bool(object["mediaAvailable"])
            let ending = bool(object["ending"])
            if recoverable || answered != nil || media != nil || ending != nil {
                return .progress(.init(state: state, answered: answered == true, mediaAvailable: media,
                                       recoverable: recoverable, ending: ending == true))
            }
            return .state(state)
        case "audio":
            guard let encoded = object["payload"] as? String, let pcm = Data(base64Encoded: encoded),
                  !pcm.isEmpty, pcm.count <= 9_600, pcm.count.isMultiple(of: 2) else { return nil }
            return .audio(pcm)
        case "error":
            guard let code = code(object["code"]) else { return nil }
            return .failure(code)
        default: return nil
        }
    }

    private static func bool(_ value: Any?) -> Bool? {
        guard let value = value as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
        return value.boolValue
    }

    private static func code(_ value: Any?) -> String? {
        guard let code = value as? String, !code.isEmpty, code.count <= 100,
              code.allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_") }) else { return nil }
        return code
    }
}

/// An older gateway can omit these counters. Invalid or partial diagnostics
/// never interrupt the terminal acknowledgement.
struct CallGatewayMediaCounters: Decodable, Sendable {
    let phoneInputFrames: Int
    let phoneInputActiveFrames: Int
    let carrierOutputFrames: Int
    let carrierOutputActiveFrames: Int
    let carrierInputFrames: Int

    static func decode(_ value: Any?) -> Self? {
        guard let object = value as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: object),
              let result = try? JSONDecoder().decode(Self.self, from: data),
              (0...10_000_000).contains(result.phoneInputFrames),
              (0...10_000_000).contains(result.carrierOutputFrames),
              (0...10_000_000).contains(result.carrierInputFrames),
              (0...result.phoneInputFrames).contains(result.phoneInputActiveFrames),
              (0...result.carrierOutputFrames).contains(result.carrierOutputActiveFrames) else { return nil }
        return result
    }
}
