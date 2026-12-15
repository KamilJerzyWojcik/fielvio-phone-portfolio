import Foundation

public enum MobileFailure: Error, Equatable, Sendable {
    case alreadyActive, unsupportedPair
}

public struct SessionIdentity: Equatable, Sendable {
    public let session: String
    public let epoch: String
    public init(session: String = UUID().uuidString, epoch: String = UUID().uuidString) { self.session = session; self.epoch = epoch }
}
public enum JSONValue: Codable, Equatable, Sendable {
    case string(String), number(Double), bool(Bool), object([String: JSONValue]), array([JSONValue]), null
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let x = try? c.decode(Bool.self) { self = .bool(x) }
        else if let x = try? c.decode(String.self) { self = .string(x) }
        else if let x = try? c.decode(Double.self) { self = .number(x) }
        else if let x = try? c.decode([String: JSONValue].self) { self = .object(x) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self { case .string(let x): try c.encode(x); case .number(let x): try c.encode(x); case .bool(let x): try c.encode(x); case .object(let x): try c.encode(x); case .array(let x): try c.encode(x); case .null: try c.encodeNil() }
    }
    public var string: String? { if case .string(let x) = self { return x }; return nil }
    public var object: [String: JSONValue]? { if case .object(let x) = self { return x }; return nil }
    public var integer: Int? { if case .number(let x) = self, x.isFinite, x.rounded() == x, abs(x) < 9e15 { return Int(x) }; return nil }
    public var boolean: Bool? { if case .bool(let x) = self { return x }; return nil }
}

public enum CloseEvidence {
    public static func isComplete(_ receipt: [String: JSONValue], inputDrained: Bool) -> Bool {
        inputDrained && receipt["providerClosed"]?.boolean == true && receipt["captureComplete"]?.boolean == true
            && receipt["openTurnCount"]?.integer == 0 && receipt["wireIncomplete"]?.boolean == false
    }
}

/// Session-scoped events are fenced; process-wide failures must still reach the owner.
public enum RuntimeSignal: Equatable, Sendable {
    case ignore, failure(String), closed([String: JSONValue]), payload([String: JSONValue])
    public static func route(_ event: [String: JSONValue], for identity: SessionIdentity) -> Self {
        let kind = event["event"]?.string
        let scoped = event["session_id"] != nil || event["epoch_id"] != nil
        if !scoped, kind == "runtime_error" {
            return .failure(event["error"]?.object?["code"]?.string ?? "RUNTIME_FAILED")
        }
        guard event["session_id"]?.string == identity.session, event["epoch_id"]?.string == identity.epoch else { return .ignore }
        switch kind {
        case "live_error", "runtime_error": return .failure("LIVE_PROVIDER_FAILED")
        case "live_closed": return .closed(event["receipt"]?.object ?? [:])
        default: if let payload = event["payload"]?.object { return .payload(payload) }; return .ignore
        }
    }
}
