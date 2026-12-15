import XCTest
@testable import FielvioPhone

final class LiveControlEventDecoderTests: XCTestCase {
    func testLargeStartedUpdatedAndUnknownEventsRemainIntact() throws {
        let padding = String(repeating: "x", count: 300_000)
        for kind in ["session.started", "session.updated", "future.unknown"] {
            let value: [String: JSONValue] = ["type": .string(kind), "payload": .string(padding)]
            let raw = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            XCTAssertGreaterThan(raw.utf8.count, 256 * 1_024)
            for source in [LiveControlEventDecoder.Source.nativeEnvelope, .dataChannel] {
                XCTAssertEqual(try LiveControlEventDecoder.decode(raw, source: source), value)
            }
            let envelope: [String: JSONValue] = ["type": .string("event"), "event": .string(raw)]
            let envelopeJSON = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
            XCTAssertEqual(try LiveControlEventDecoder.decode(envelopeJSON, source: .nativeEnvelope), envelope)
        }
    }

    func testKindSelectionPreservesTypeThenEventFallback() throws {
        for raw in [#"{"event":"session.started"}"#,
                    #"{"type":null,"event":"session.started"}"#,
                    #"{"type":42,"event":"session.started"}"#,
                    #"{"type":"future.unknown","event":"session.started"}"#] {
            let expected = try JSONDecoder().decode([String: JSONValue].self, from: Data(raw.utf8))
            for source in [LiveControlEventDecoder.Source.nativeEnvelope, .dataChannel] {
                XCTAssertEqual(try LiveControlEventDecoder.decode(raw, source: source), expected)
            }
        }
    }

    func testInvalidJSONOrKindThrowsOnlySourceSpecificCodeWithoutPayload() {
        let sentinel = "controlled-secret-not-for-errors"
        let invalid = ["", "{", "[]", "null", "true", "42", "\"\(sentinel)\"", "{}",
            #"{"type":null}"#, #"{"type":false}"#, #"{"type":[]}"#, #"{"type":{}}"#,
            #"{"type":""}"#, #"{"event":""}"#, #"{"event":42}"#,
            #"{"type":"","event":"session.started"}"#,
            "{\"type\":\"\(sentinel)", "{\"payload\":\"\(sentinel)\"}"]
        for (source, code) in [(LiveControlEventDecoder.Source.nativeEnvelope, "RTC_NATIVE_EVENT_INVALID"),
                               (.dataChannel, "RTC_EVENT_INVALID")] {
            for raw in invalid {
                XCTAssertThrowsError(try LiveControlEventDecoder.decode(raw, source: source)) { error in
                    XCTAssertEqual((error as? RuntimeFailure)?.code, code)
                    XCTAssertEqual(error.localizedDescription, code)
                    XCTAssertFalse(String(describing: error).contains(sentinel))
                }
            }
        }
    }

    func testNativeDeliveryReportsInvalidEnvelopeAndPreservesValidCallback() {
        let media = NativeMedia(), received = ControlEventRecorder()
        let invalid = ["{", "[]", #"{"private":"controlled-secret-not-for-errors"}"#]
        for raw in invalid { media.deliverNativeEvent(raw) { received.append($0) } }
        XCTAssertEqual(received.values, Array(repeating:
            ["type": .string("error"), "code": .string("RTC_NATIVE_EVENT_INVALID")], count: invalid.count))
        media.deliverNativeEvent(#"{"type":"input_started"}"#) { received.append($0) }
        XCTAssertEqual(received.values.last, ["type": .string("input_started")])
        XCTAssertEqual(received.values.count, invalid.count + 1)
        XCTAssertFalse(media.append([]), "There is no native handle or audio in this boundary test")
        XCTAssertEqual(media.lastInputRejection?.inputStartedEventReceived, true)
    }
}

private final class ControlEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [[String: JSONValue]] = []
    var values: [[String: JSONValue]] { lock.withLock { stored } }
    func append(_ value: [String: JSONValue]) { lock.withLock { stored.append(value) } }
}
