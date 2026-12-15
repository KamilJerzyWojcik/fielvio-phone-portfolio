import Foundation
import XCTest
@testable import FielvioPhone

final class CallRecoveryTransportTests: XCTestCase {
    func testAnsweredMilestoneStopsRingingBeforeMediaIsReady() throws {
        let wire = Data(#"{"type":"state","state":"preparing","answered":true,"recoverable":true,"mediaAvailable":false}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(wire), .progress(.init(state: .preparing, answered: true, recoverable: true)))
        let pending = Data(#"{"type":"state","state":"connected","ending":true,"recoverable":true,"mediaAvailable":true}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(pending), .progress(.init(state: .connected, recoverable: true, ending: true)))
        let bogusAvailability = Data(#"{"type":"state","state":"ringing","recoverable":true,"mediaAvailable":true}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(bogusAvailability), .progress(.init(state: .ringing, recoverable: true)))
    }

    func testEndCauseAndReceiptAreIndependentAndLegacyRemainsCompatible() {
        let wire = Data(#"{"type":"state","state":"ended","terminationConfirmed":false,"recoverable":true,"endReason":"PHONE_DISCONNECTED","failureCode":"HANGUP_UNCONFIRMED","releaseAfterMs":1780000000123,"canRelease":true}"#.utf8)
        let expected = CallGatewayEnd(confirmed: false, reason: "PHONE_DISCONNECTED", failureCode: "HANGUP_UNCONFIRMED",
                                      releaseAfterMs: 1_780_000_000_123, canRelease: true)
        XCTAssertEqual(CallGatewayMessage.decode(wire), .ended(expected))

        let malformedFlags = Data(#"{"type":"state","state":"ended","terminationConfirmed":1,"recoverable":true,"canRelease":1}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(malformedFlags), .ended(.init(confirmed: false)))
        let legacy = Data(#"{"type":"state","state":"ended","terminationConfirmed":true}"#.utf8)
        XCTAssertEqual(CallGatewayMessage.decode(legacy), .termination(confirmed: true))
    }

    func testRestartAcceptsLateConfirmationWithoutSendingStopOrDial() async throws {
        let store = CallRecoveryKeychain(account: "recovery-test-\(UUID())")
        var receipt = try CallRecoveryReceipt.create(origin: URL(string: "https://calls.example.test")!)
        receipt.negotiated = true
        try store.save(receipt)
        defer { try? store.clear(id: receipt.id) }
        let observer = RecoveryEvents()
        let remote = RecoveryHTTPFixture([
            .reply(#"{"type":"state","state":"ended","recoverable":true,"terminationConfirmed":false,"endReason":"REMOTE_END"}"#),
            .reply(#"{"type":"state","state":"ended","recoverable":true,"terminationConfirmed":true,"endReason":"REMOTE_END"}"#)
        ])
        let transport = CallGatewayTransport(store: store, sendHTTP: { try await remote.send($0) })
        let restored = try await transport.restore { observer.add($0) }
        XCTAssertTrue(restored)
        try await eventually { observer.contains(.ended(.init(confirmed: false, reason: "REMOTE_END"))) }
        XCTAssertEqual(try store.load()?.id, receipt.id)
        try await eventually { observer.contains(.ended(.init(confirmed: true, reason: "REMOTE_END"))) }
        try await eventually { (try? store.load()) == nil }
        let requests = await remote.requestSnapshot()
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
        XCTAssertTrue(requests.allSatisfy { $0.url?.path == "/v1/calls/sessions/\(receipt.identifier)" && $0.url?.query == nil })
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(receipt.proof)" })
    }

    func testRestartChecksStatusAfterLostEndResponseInsteadOfRepeatingIt() async throws {
        let store = CallRecoveryKeychain(account: "recovery-test-\(UUID())")
        var receipt = try CallRecoveryReceipt.create(origin: URL(string: "https://calls.example.test")!)
        receipt.negotiated = true
        receipt.endRequested = true
        try store.save(receipt)
        defer { try? store.clear(id: receipt.id) }
        let observer = RecoveryEvents()
        let remote = RecoveryHTTPFixture([
            .lostResponse,
            .reply(#"{"type":"state","state":"preparing","recoverable":true,"ending":true}"#),
            .reply(#"{"type":"state","state":"ended","recoverable":true,"terminationConfirmed":true,"endReason":"LOCAL_END"}"#)
        ])
        let transport = CallGatewayTransport(store: store, sendHTTP: { try await remote.send($0) })
        let restored = try await transport.restore { observer.add($0) }
        XCTAssertTrue(restored)
        try await eventually { observer.contains(.ended(.init(confirmed: true, reason: "LOCAL_END"))) }
        let path = "/v1/calls/sessions/\(receipt.identifier)"
        let requests = await remote.requestSnapshot()
        XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "GET"])
        XCTAssertEqual(requests.compactMap { $0.url?.path }, [path + "/end", path, path])
    }

    func testRecoveryProofIsBoundToTheCallAndNeverInTheURL() throws {
        let receipt = try CallRecoveryReceipt.create(origin: URL(string: "https://calls.example.test")!)
        let request = receipt.request(socket: true)
        XCTAssertTrue(receipt.valid)
        XCTAssertEqual(receipt.hash.count, 64)
        XCTAssertEqual(request.url?.scheme, "wss")
        XCTAssertEqual(request.url?.path, "/v1/calls/sessions/\(receipt.identifier)/socket")
        XCTAssertNil(request.url?.query)
        XCTAssertFalse(request.url?.absoluteString.contains(receipt.proof) ?? true)
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(receipt.proof)")
    }

    private func eventually(_ predicate: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !predicate(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(predicate())
    }
}

private final class RecoveryEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [CallGatewayMessage] = []

    func add(_ event: CallGatewayMessage) { lock.withLock { events.append(event) } }
    func contains(_ event: CallGatewayMessage) -> Bool { lock.withLock { events.contains(event) } }
}

private actor RecoveryHTTPFixture {
    enum Response { case reply(String), lostResponse }
    private var responses: [Response]
    private var requests: [URLRequest] = []

    init(_ responses: [Response]) { self.responses = responses }

    func send(_ request: URLRequest) throws -> (Data, URLResponse) {
        requests.append(request)
        switch try XCTUnwrap(responses.isEmpty ? nil : responses.removeFirst()) {
        case .reply(let json):
            let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data(json.utf8), response)
        case .lostResponse: throw URLError(.timedOut)
        }
    }

    func requestSnapshot() -> [URLRequest] { requests }
}
