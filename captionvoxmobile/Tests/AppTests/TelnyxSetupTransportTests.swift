import Foundation
import XCTest
@testable import FielvioPhone

@MainActor
final class TelnyxSetupTransportTests: XCTestCase {
    private let origin = URL(string: "https://calls.example")!
    private let number = "+48111222333"
    private var token: String { "fp2_" + String(repeating: "b", count: 43) }
    private var deadline: Int { Int(Date().timeIntervalSince1970) + 240 }

    func testExchangeRequestsV2AndKeepsNumberSelectionSeparateFromReadiness() async throws {
        let json = "{\"numbers\":[{\"number\":\"\(number)\"}],\"connectionToken\":\"\(token)\",\"selectionExpiresAt\":\(deadline)}"
        let client = transport(status: 200, json: json) { request in
            XCTAssertEqual(request.url?.path, "/v1/calls/telnyx/exchange")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
            XCTAssertEqual(body?["version"] as? Int, 2)
            XCTAssertEqual(body?["code"] as? String, "sample-code")
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
        let choices = try await client.exchange(code: "sample-code", verifier: "sample-verifier", endpoint: origin)
        let pending = try XCTUnwrap(choices.first)
        XCTAssertEqual(pending.fromNumber, number)
        XCTAssertTrue(pending.isSelectable)
        XCTAssertTrue(pending.isRenewable)
        XCTAssertFalse(pending.isCurrent)
        XCTAssertNil(pending.expiresAt)
    }

    func testEmptyExchangeNeedsNoGrant() async throws {
        let noNumber = try await transport(status: 200, json: #"{"numbers":[]}"#)
            .exchange(code: "code", verifier: "verifier", endpoint: origin)
        XCTAssertTrue(noNumber.isEmpty)
    }

    func testExchangeAcceptsTheDeployedGatewayGrantWithoutRepeatingOAuth() async throws {
        let expiry = deadline
        let grant = legacyGrant(expiresAt: expiry)
        var requests = 0
        let choices = try await transport(status: 200, json: legacyResponse(grant: grant, expiresAt: expiry)) { request in
            requests += 1
            XCTAssertEqual(request.url?.path, "/v1/calls/telnyx/exchange")
        }.exchange(code: "code", verifier: "verifier", endpoint: origin)
        XCTAssertEqual(requests, 1)
        let choice = try XCTUnwrap(choices.first)
        XCTAssertEqual(choice.fromNumber, number)
        XCTAssertEqual(choice.accessCode, grant)
        XCTAssertEqual(choice.expiresAt, Date(timeIntervalSince1970: Double(expiry)))
        XCTAssertTrue(choice.isSelectable)
        XCTAssertFalse(choice.isRenewable)
    }

    func testExchangeRejectsMalformedMixedAndExpiredGrants() async {
        let expiry = deadline
        let invalidPayloads = [
            legacyResponse(grant: "legacy", expiresAt: expiry),
            legacyResponse(grant: legacyGrant(expiresAt: expiry), expiresAt: expiry + 1),
            legacyResponse(grant: legacyGrant(expiresAt: expiry), expiresAt: expiry, extra: ",\"connectionToken\":\"\(token)\""),
            legacyResponse(grant: legacyGrant(expiresAt: expiry), expiresAt: expiry, extra: ",\"connectionToken\":\"\(token)\",\"selectionExpiresAt\":\(expiry)")
        ]
        for payload in invalidPayloads {
            await expect("CALLS_TELNYX_RESPONSE_INVALID") {
                _ = try await transport(status: 200, json: payload).exchange(code: "code", verifier: "verifier", endpoint: origin)
            }
        }
        await expect("TELNYX_REAUTH_REQUIRED") {
            let expired = legacyResponse(grant: legacyGrant(expiresAt: 1), expiresAt: 1)
            _ = try await transport(status: 200, json: expired).exchange(code: "code", verifier: "verifier", endpoint: origin)
        }
    }

    private func legacyGrant(expiresAt: Int) -> String {
        "cvx1.\(expiresAt).\(String(repeating: "a", count: 22)).\(String(repeating: "b", count: 43))"
    }

    private func legacyResponse(grant: String, expiresAt: Int, extra: String = "") -> String {
        "{\"numbers\":[{\"number\":\"\(number)\",\"accessCode\":\"\(grant)\",\"expiresAt\":\(expiresAt)}]\(extra)}"
    }

    func testConfirmedAndRenewedAccessIsBoundToSelectedNumberAndUsesSameBearer() async throws {
        let pending = CallServiceConfiguration(baseURL: origin, accessCode: token, fromNumber: number,
            selectionExpiresAt: Date(timeIntervalSince1970: Double(deadline)))
        let approved = "{\"fromNumber\":\"\(number)\",\"expiresAt\":\(deadline)}"
        let confirmed = try await transport(status: 200, json: approved) { request in
            XCTAssertEqual(request.url?.path, "/v1/calls/telnyx/confirm")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.token)")
            let body = try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
            XCTAssertEqual(body, ["number": self.number])
        }.confirm(pending)

        XCTAssertTrue(confirmed.isCurrent)
        XCTAssertNil(confirmed.selectionExpiresAt)
        XCTAssertEqual(confirmed.accessCode, token)

        let renewed = try await transport(status: 200, json: approved) { request in
            XCTAssertEqual(request.url?.path, "/v1/calls/telnyx/renew")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.token)")
            XCTAssertNil(request.httpBody)
        }.renew(confirmed)
        XCTAssertTrue(renewed.isCurrent)
        XCTAssertEqual(renewed.fromNumber, number)
        XCTAssertEqual(renewed.accessCode, token)

        try await transport(status: 204, json: "") { request in
            XCTAssertEqual(request.url?.path, "/v1/calls/telnyx/connection")
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(self.token)")
        }.disconnect(renewed)

        await expect("TELNYX_REAUTH_REQUIRED") {
            _ = try await transport(status: 200, json: "{\"fromNumber\":\"+48221234567\",\"expiresAt\":\(deadline)}")
                .renew(confirmed)
        }
    }

    func testRenewalSeparatesRejectedProofFromTransientServiceFailure() async {
        let expired = CallServiceConfiguration(baseURL: origin, accessCode: token, fromNumber: number, expiresAt: .distantPast)
        let body = #"{"error":"TELNYX_REAUTH_REQUIRED"}"#
        await expect("TELNYX_REAUTH_REQUIRED") { _ = try await transport(status: 409, json: body).renew(expired) }
        await expect("CALLS_ACCESS_REJECTED") { _ = try await transport(status: 401, json: "{}").renew(expired) }
        await expect("CALLS_TELNYX_SERVICE_UNAVAILABLE") {
            _ = try await transport(status: 502, json: body).renew(expired)
        }
    }

    func testVerificationRejectsDifferentOutgoingNumberWithoutRequiringSenderInManualSetup() throws {
        let configuration = CallServiceConfiguration(baseURL: origin, accessCode: token, fromNumber: number)
        let response = Data(#"{"configured":true,"fromNumber":"+48221234567"}"#.utf8)
        XCTAssertThrowsError(try CallGatewayTransport.validateConfiguration(response, status: 200, expectedNumber: configuration.fromNumber)) {
            XCTAssertEqual(($0 as? RuntimeFailure)?.code, "TELNYX_REAUTH_REQUIRED")
        }
        XCTAssertNoThrow(try CallGatewayTransport.validateConfiguration(response, status: 200, expectedNumber: nil))
        XCTAssertThrowsError(try CallGatewayTransport.validateConfiguration(Data(#"{"configured":1}"#.utf8),
                                                                           status: 200, expectedNumber: nil)) {
            XCTAssertEqual(($0 as? RuntimeFailure)?.code, "CALLS_CONFIGURATION_REJECTED")
        }
    }

    func testPendingSelectionCannotEnterKeychain() {
        let pending = CallServiceConfiguration(baseURL: origin, accessCode: token, fromNumber: number,
            selectionExpiresAt: Date(timeIntervalSince1970: Double(deadline)))
        let storage = CallServiceCredentials(account: "pending-selection-test-\(UUID().uuidString)")
        defer { try? storage.clear() }
        XCTAssertThrowsError(try storage.save(pending)) {
            XCTAssertEqual(($0 as? RuntimeFailure)?.code, "CALLS_CONFIGURATION_INVALID")
        }
        XCTAssertNil(try storage.load())
    }

    private func transport(status: Int, json: String, verify: @escaping (URLRequest) throws -> Void = { _ in }) -> TelnyxSetupTransport {
        TelnyxSetupTransport { request in
            try verify(request)
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: status,
                                                        httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        }
    }

    private func expect(_ code: String, _ attempt: () async throws -> Void) async {
        do { try await attempt(); XCTFail("Expected \(code)") }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, code) }
    }
}
