import Foundation

/// One startup RPC and its independently delivered terminal event. A runtime
/// lease can publish its terminal receipt before returning the actual RPC error.
/// Defer only that event's error classification, never the receipt itself.
@MainActor
final class LiveStartEvidence {
    private static let closeReasons: Set<String> = ["owner_cancelled_or_failed", "transport_closed", "provider_closed",
        "close_write_failed", "close_timeout", "queue_overflow", "write_failed", "owner_closed",
        "event_too_large", "invalid_event", "provider_error", "delegation_unsupported",
        "read_failed", "transport_close_failed"]
    private(set) var attempted = false
    private(set) var awaitingReply = false
    private(set) var replyReceived = false
    private(set) var rpcFailureCode: String?
    private var terminalReceived = false

    func request(_ operation: () async throws -> [String: JSONValue]) async throws -> [String: JSONValue] {
        guard !attempted else { throw RuntimeFailure(code: "LIVE_START_ALREADY_ATTEMPTED") }
        attempted = true; awaitingReply = true
        let reply: [String: JSONValue]
        do { reply = try await operation() }
        catch {
            awaitingReply = false
            let code = Self.safeFailureCode(error)
            rpcFailureCode = code
            throw RuntimeFailure(code: code)
        }
        awaitingReply = false; replyReceived = true
        guard !terminalReceived else { throw RuntimeFailure(code: "LIVE_CLOSED_UNEXPECTEDLY") }
        return reply
    }

    /// Return true only when the terminal event itself should fail the session.
    /// A failed startup reply already owns its more specific error.
    func observeTerminal() -> Bool {
        terminalReceived = true
        return !awaitingReply && rpcFailureCode == nil
    }

    static func safeFailureCode(_ error: Error) -> String {
        if error is CancellationError { return "CANCELLED" }
        return safeCode((error as? RuntimeFailure)?.code ?? "LIVE_START_FAILED")
    }
    static func safeCode(_ code: String) -> String {
        let bytes = Array(code.utf8)
        guard (1...80).contains(bytes.count), let first = bytes.first, (65...90).contains(first),
              bytes.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) || $0 == 95 }) else {
            return "LIVE_START_FAILED"
        }
        return code
    }

    /// Fixed keys, booleans, bounded integer metrics and allowlisted categories only. This never copies
    /// provider payloads, identifiers, messages, prompts, SDP or credentials.
    func diagnosticSnapshot(receipt: [String: JSONValue]?, inputDrained: Bool?,
                            rtcConnected: Bool, channelOpen: Bool, providerStarted: Bool) -> [String: JSONValue] {
        let rawReason = receipt?["reason"]?.string ?? ""
        let reason = receipt == nil ? "missing" : (Self.closeReasons.contains(rawReason) ? rawReason : "unknown")
        var snapshot: [String: JSONValue] = ["startAttempted": .bool(attempted), "startReplyReceived": .bool(replyReceived),
            "startupFailureCode": .string(rpcFailureCode ?? "none"), "terminalObserved": .bool(terminalReceived),
            "rtcConnected": .bool(rtcConnected), "channelOpen": .bool(channelOpen), "providerStarted": .bool(providerStarted),
            "receiptPresent": .bool(receipt != nil), "receiptReason": .string(reason),
            "providerClosed": .bool(receipt?["providerClosed"]?.boolean == true),
            "sessionCloseSent": .bool(receipt?["sessionCloseSent"]?.boolean == true),
            "captureComplete": .bool(receipt?["captureComplete"]?.boolean == true),
            "wireIncomplete": .bool(receipt?["wireIncomplete"]?.boolean == true),
            "hasOpenTurns": .bool((receipt?["openTurnCount"]?.integer ?? 0) > 0),
            "hadProviderEvents": .bool((receipt?["lastSeq"]?.integer ?? 0) > 0),
            "inputDrainChecked": .bool(inputDrained != nil), "inputDrained": .bool(inputDrained == true)]
        for key in ["sidebandAudioEvents", "sidebandAudioBytes", "sidebandAudioMaxBytes",
                    "sidebandAudioOverControlLimitEvents", "sidebandFaultBytes"] {
            if case .number(let value) = receipt?[key], value.isFinite,
               value >= 0, value <= 9_007_199_254_740_991, value.rounded(.towardZero) == value {
                snapshot[key] = .number(value == 0 ? 0 : value)
            }
        }
        let categories: [String: Set<String>] = [
            "sidebandFaultReason": ["event_too_large", "invalid_event"],
            "sidebandFaultCategory": ["non_audio", "invalid"],
            "sidebandCloseReason": Self.closeReasons
        ]
        for (key, allowed) in categories {
            if let value = receipt?[key]?.string, allowed.contains(value) { snapshot[key] = .string(value) }
        }
        return snapshot
    }
}
