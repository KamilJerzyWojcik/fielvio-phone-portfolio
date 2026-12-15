import XCTest
@testable import FielvioPhone

@MainActor
final class LiveStartEvidenceTests: XCTestCase {
    func testTerminalBeforeRPCFailurePreservesCauseAndIncompleteReceiptMeaning() async throws {
        for code in ["LIVE_CREATE_UNCERTAIN", "SIDEBAND_CONNECT_FAILED", "LIVE_CREATE_REJECTED"] {
            let evidence = LiveStartEvidence()
            do {
                _ = try await evidence.request {
                    XCTAssertFalse(evidence.observeTerminal(), "A pending RPC still owns its startup outcome")
                    throw RuntimeFailure(code: code)
                }
                XCTFail("Failed startup was accepted")
            } catch { XCTAssertTrue((error as? RuntimeFailure)?.code == code) }
            XCTAssertFalse(evidence.observeTerminal(), "A later terminal event cannot replace the original failure")
            let snapshot = evidence.diagnosticSnapshot(receipt: incompleteReceipt, inputDrained: true,
                rtcConnected: false, channelOpen: false, providerStarted: false)
            XCTAssertEqual(snapshot["startupFailureCode"], .string(code))
            XCTAssertEqual(snapshot["startReplyReceived"], .bool(false))
            XCTAssertEqual(snapshot["receiptReason"], .string("owner_cancelled_or_failed"))
            XCTAssertEqual(snapshot["providerClosed"], .bool(false))
            XCTAssertEqual(snapshot["sessionCloseSent"], .bool(false))
        }
    }

    func testSuccessfulReplyAfterTerminalIsStillUnexpectedClosure() async throws {
        let evidence = LiveStartEvidence()
        do {
            _ = try await evidence.request {
                XCTAssertFalse(evidence.observeTerminal())
                return ["sdp": .string("controlled-answer")]
            }
            XCTFail("An already closed session became ready")
        } catch { XCTAssertTrue((error as? RuntimeFailure)?.code == "LIVE_CLOSED_UNEXPECTEDLY") }
        XCTAssertTrue(evidence.replyReceived)
        XCTAssertNil(evidence.rpcFailureCode, "A successful RPC must not be relabelled as a failed RPC")
    }

    func testTerminalAfterSuccessfulReplyFailsAndIndependentEpochHasNoOldFailure() async throws {
        let old = LiveStartEvidence()
        _ = try await old.request { ["sdp": .string("controlled-answer")] }
        XCTAssertTrue(old.observeTerminal())
        let next = LiveStartEvidence()
        let reply = try await next.request { ["sdp": .string("next-answer")] }
        XCTAssertEqual(reply["sdp"], .string("next-answer"))
        XCTAssertNil(next.rpcFailureCode)
    }

    func testUnsafeRPCErrorCodesAreSanitizedWithoutRawErrorDescriptions() async throws {
        for code in ["FAILURE\n", "provider detail with credential", "https://private.invalid/token", String(repeating: "X", count: 81)] {
            let evidence = LiveStartEvidence()
            do { _ = try await evidence.request { throw RuntimeFailure(code: code) }; XCTFail("Error disappeared") }
            catch { XCTAssertTrue((error as? RuntimeFailure)?.code == "LIVE_START_FAILED") }
            XCTAssertEqual(evidence.rpcFailureCode, "LIVE_START_FAILED")
        }
    }

    func testDiagnosticProjectionCopiesOnlyFixedBooleanAndCategoricalFields() async throws {
        let evidence = LiveStartEvidence()
        let privateText = "controlled-private-data"
        var receipt = incompleteReceipt
        receipt["reason"] = .string(privateText)
        receipt["access_token"] = .string(privateText)
        receipt["message"] = .string(privateText)
        receipt["openTurnCount"] = .number(3)
        receipt["lastSeq"] = .number(9)
        let snapshot = evidence.diagnosticSnapshot(receipt: receipt, inputDrained: nil,
            rtcConnected: false, channelOpen: false, providerStarted: false)
        let serialized = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        XCTAssertFalse(serialized.contains(privateText))
        XCTAssertNil(snapshot["access_token"]); XCTAssertNil(snapshot["message"])
        XCTAssertEqual(snapshot["receiptReason"], .string("unknown"))
        XCTAssertEqual(snapshot["inputDrainChecked"], .bool(false))
        XCTAssertEqual(snapshot["hasOpenTurns"], .bool(true))
        XCTAssertEqual(snapshot["hadProviderEvents"], .bool(true))
        XCTAssertTrue(snapshot.values.allSatisfy { value in
            switch value { case .bool, .string: true; default: false }
        })
    }

    func testSidebandMetricsProjectOnlyBoundedNonnegativeIntegers() throws {
        let keys = ["sidebandAudioEvents", "sidebandAudioBytes", "sidebandAudioMaxBytes",
                    "sidebandAudioOverControlLimitEvents", "sidebandFaultBytes"]
        let maximum = 9_007_199_254_740_991.0
        for key in keys {
            for value in [0.0, 1.0, maximum] {
                let snapshot = project([key: .number(value)])
                XCTAssertEqual(snapshot[key], .number(value), key)
                XCTAssertNoThrow(try JSONEncoder().encode(snapshot))
            }
            for value: JSONValue in [.number(-1), .number(0.5), .number(maximum + 1),
                .number(.nan), .number(.infinity), .number(-.infinity), .string("12"),
                .bool(true), .object(["payload": .string("private")]), .array([.number(1)]), .null] {
                let snapshot = project([key: value])
                XCTAssertNil(snapshot[key], key)
                XCTAssertNoThrow(try JSONEncoder().encode(snapshot))
            }
        }
    }

    func testSidebandFaultProjectionAcceptsOnlyFixedCategoriesAndNoRawPayload() throws {
        let fields = [
            "sidebandFaultReason": ["event_too_large", "invalid_event"],
            "sidebandFaultCategory": ["non_audio", "invalid"],
            "sidebandCloseReason": ["owner_cancelled_or_failed", "transport_closed", "provider_closed",
                "close_write_failed", "close_timeout", "queue_overflow", "write_failed", "owner_closed",
                "event_too_large", "invalid_event", "provider_error", "delegation_unsupported",
                "read_failed", "transport_close_failed"]
        ]
        for (key, values) in fields {
            for value in values { XCTAssertEqual(project([key: .string(value)])[key], .string(value), key) }
            for value: JSONValue in [.string("controlled-private-data"), .string("audio"), .string("audio\n"), .number(1), .bool(true), .null] {
                XCTAssertNil(project([key: value])[key], key)
            }
        }
        let snapshot = project(["sidebandFaultReason": .string("controlled-private-data"),
            "sidebandPayload": .string("controlled-private-data"), "sidebandAudioBytes": .number(24)])
        let encoded = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        XCTAssertFalse(encoded.contains("controlled-private-data"))
        XCTAssertNil(snapshot["sidebandPayload"])
        XCTAssertEqual(snapshot["sidebandAudioBytes"], .number(24))
    }

    private func project(_ receipt: [String: JSONValue]) -> [String: JSONValue] {
        LiveStartEvidence().diagnosticSnapshot(receipt: receipt, inputDrained: nil,
            rtcConnected: false, channelOpen: false, providerStarted: false)
    }

    private var incompleteReceipt: [String: JSONValue] {
        ["providerClosed": .bool(false), "captureComplete": .bool(false), "wireIncomplete": .bool(true),
         "sessionCloseSent": .bool(false), "openTurnCount": .number(0), "lastSeq": .number(0),
         "reason": .string("owner_cancelled_or_failed")]
    }
}
