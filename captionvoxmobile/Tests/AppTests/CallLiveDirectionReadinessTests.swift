import XCTest
@testable import FielvioPhone

/// Real direction, runtime signal routing, native callback delivery and cleanup.
/// Only the runtime/media boundaries and clock are controlled; no auth or I/O.
@MainActor
final class CallLiveDirectionReadinessTests: XCTestCase {
    func testEarlyVersionAliasesReachReadyAcrossBothChannels() async throws {
        for kind in ["session.started", "session.updated"] {
            let fixture = DirectionReadinessFixture()
            fixture.media.answerEvents = [fixture.media.connection, fixture.media.channel]
            await fixture.runtime.setStartAction {
                await fixture.runtime.emitPayload(DirectionReadinessFixture.started(kind))
                await fixture.flush()
            }
            try await fixture.start()
            XCTAssertEqual(fixture.media.starts, 1)
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["providerStarted"], .bool(true))
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["readinessSidebandBeforeClosing"], .number(1))
            let stopped = await fixture.direction.stop()
            XCTAssertNil(stopped)
            XCTAssertTrue(fixture.failures.values.isEmpty)
        }
    }

    func testFinalBoundaryCallbackIsAcceptedButLateCallbackCannotReopenTimedOutDirection() async throws {
        for late in [false, true] {
            let fixture = DirectionReadinessFixture()
            fixture.clock.onStep = {
                if fixture.clock.ticks == 1_500 {
                    if late { fixture.clock.time += 0.001 }
                    fixture.media.payload(DirectionReadinessFixture.started())
                }
            }
            if late {
                await fixture.expectFailure("LIVE_PROVIDER_START_TIMEOUT")
                XCTAssertEqual(fixture.direction.diagnosticSnapshot["providerStarted"], .bool(false))
                XCTAssertEqual(fixture.direction.diagnosticSnapshot["readyWaitMissingGateMask"], .number(4))
                fixture.media.payload(["type": .string("error")])
                fixture.media.payload(["type": .string("session.closed")])
                fixture.media.payload(DirectionReadinessFixture.started())
                await fixture.flush()
                XCTAssertEqual(fixture.failures.values, ["LIVE_PROVIDER_START_TIMEOUT"], "Late callbacks cannot replace the timeout before caller cleanup")
                XCTAssertEqual(fixture.direction.diagnosticSnapshot["readinessStartedAfterClosing"], .number(1))
                XCTAssertEqual(fixture.media.starts, 0)
            } else {
                try await fixture.start()
                XCTAssertEqual(fixture.media.starts, 1)
                XCTAssertEqual(fixture.direction.diagnosticSnapshot["readyWaitElapsedMilliseconds"], .number(15_000))
            }
            let stopped = await fixture.direction.stop()
            XCTAssertNil(stopped)
        }
    }

    func testMalformedAndKnownInvalidEventsFailInsteadOfSilentlyTimingOut() async throws {
        let cases: [([String: JSONValue], String)] = [
            (["type": .string("data"), "event": .string("{not-json")], "RTC_EVENT_INVALID"),
            (["type": .string("data"), "event": .string("{\"type\":\"session.started\"}")], "LIVE_READINESS_EVENT_INVALID"),
            (["type": .string("error"), "code": .string("RTC_NATIVE_EVENT_INVALID")], "RTC_NATIVE_EVENT_INVALID")
        ]
        for (event, code) in cases {
            let fixture = DirectionReadinessFixture()
            fixture.media.answerEvents.append(event)
            await fixture.expectFailure(code)
            XCTAssertEqual(fixture.media.starts, 0)
            XCTAssertLessThan(fixture.clock.time, 15)
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["receiptPresent"], .bool(false))
            let stopped = await fixture.direction.stop()
            XCTAssertNil(stopped)
        }
    }

    func testNativeTerminalAndClosingChannelsFailWithoutInventingClosureReceipt() async throws {
        for state in ["session.closed", "closing", "closed", "2", "3"] {
            let fixture = DirectionReadinessFixture()
            if state == "session.closed" {
                fixture.media.answerEvents.append(["type": .string("data"), "event": .string("{\"type\":\"session.closed\"}")])
            } else {
                fixture.media.answerEvents.append(["type": .string("channel"), "detail": .string(state)])
            }
            await fixture.expectFailure(state == "session.closed" ? "LIVE_CLOSED_UNEXPECTEDLY" : "RTC_CHANNEL_CLOSED")
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["receiptPresent"], .bool(false))
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["captureComplete"], .bool(false))
            XCTAssertEqual(fixture.media.starts, 0)
            let stopped = await fixture.direction.stop()
            XCTAssertNil(stopped)
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["captureComplete"], .bool(true), "Only the runtime receipt can establish closure")
        }
    }

    func testStopDuringReadyWaitBeatsLateReadyButStillAcceptsTerminalReceipt() async throws {
        let fixture = DirectionReadinessFixture()
        fixture.clock.onStep = {
            fixture.direction.muteNow()
            fixture.media.payload(DirectionReadinessFixture.started())
        }
        do { try await fixture.start(); XCTFail("Stopped startup became ready") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(fixture.media.starts, 0)
        XCTAssertEqual(fixture.direction.diagnosticSnapshot["providerStarted"], .bool(false))
        await fixture.runtime.emitReceipt()
        await fixture.flush()
        XCTAssertEqual(fixture.direction.diagnosticSnapshot["receiptPresent"], .bool(true))
        let stopped = await fixture.direction.stop()
        XCTAssertNil(stopped)
        let stops = await fixture.runtime.stopRequests
        XCTAssertEqual(stops, 0, "The already received authentic receipt is reused")
        XCTAssertTrue(fixture.failures.values.isEmpty)
    }

    func testFirstFaultDuringRPCFreezesAdmissionBeforeOwnerCallbackCleanup() async throws {
        let fixture = DirectionReadinessFixture()
        await fixture.runtime.setStartAction {
            await fixture.media.payload(["type": .string("error")])
            await fixture.flush()
            await fixture.media.payload(DirectionReadinessFixture.started())
            await fixture.flush()
        }
        await fixture.expectFailure("LIVE_PROVIDER_FAILED")
        XCTAssertEqual(fixture.direction.diagnosticSnapshot["providerStarted"], .bool(false))
        XCTAssertEqual(fixture.direction.diagnosticSnapshot["readinessStartedAfterClosing"], .number(1))
        XCTAssertEqual(fixture.media.starts, 0)
        let stopped = await fixture.direction.stop()
        XCTAssertNil(stopped)
    }

    func testBothLanguageDirectionsContinueAfterFarewellUntilProviderCloses() async throws {
        let exchanges = [
            (source: "en", target: "pl", farewell: "bye bye", translatedFarewell: "do widzenia",
             followUp: "One more thing. We meet at nine.", translatedFollowUp: "Jeszcze jedno. Spotykamy się o dziewiątej."),
            (source: "pl", target: "en", farewell: "do widzenia", translatedFarewell: "bye bye",
             followUp: "Jeszcze jedno. Spotykamy się o dziewiątej.", translatedFollowUp: "One more thing. We meet at nine.")
        ]
        let nextSpeechFrame = Array(repeating: Float(0.25), count: 480)

        for exchange in exchanges {
            let fixture = DirectionReadinessFixture()
            fixture.media.answerEvents.append(["type": .string("channel"), "detail": .string("0")])
            fixture.media.answerEvents.append(fixture.media.channel)
            fixture.media.answerEvents.append(DirectionReadinessMedia.data(DirectionReadinessFixture.started()))
            try await fixture.start(source: exchange.source, target: exchange.target)
            fixture.media.transcribe(input: exchange.farewell, output: exchange.translatedFarewell)
            await fixture.flush()
            XCTAssertTrue(fixture.failures.values.isEmpty)
            XCTAssertEqual(fixture.media.mutes, 0)
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["readinessOtherBeforeClosing"], .number(2))
            XCTAssertTrue(fixture.direction.append(nextSpeechFrame), "The next utterance must still reach the media input")

            fixture.media.transcribe(input: exchange.followUp, output: exchange.translatedFollowUp)
            await fixture.flush()
            XCTAssertTrue(fixture.failures.values.isEmpty)
            XCTAssertEqual(fixture.media.mutes, 0)
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["readinessOtherBeforeClosing"], .number(4))
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["receiptPresent"], .bool(false))

            await fixture.runtime.emitReceipt()
            await fixture.flush()
            XCTAssertEqual(fixture.failures.values, ["LIVE_CLOSED_UNEXPECTEDLY"])
            XCTAssertFalse(fixture.direction.append(nextSpeechFrame), "A real simulated provider closure must fence media")
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["providerClosed"], .bool(true))
            let stopped = await fixture.direction.stop()
            XCTAssertNil(stopped)
            XCTAssertEqual(fixture.media.starts, 1)
        }
    }

    func testFirstFaultDuringFinalMediaAwaitsCannotReturnReadyOrReopenOutput() async throws {
        for faultDuringGain in [false, true] {
            let fixture = DirectionReadinessFixture()
            fixture.media.answerEvents.append(DirectionReadinessMedia.data(DirectionReadinessFixture.started()))
            if faultDuringGain { fixture.media.faultDuringGain = true }
            else { fixture.media.faultDuringStart = true }
            await fixture.expectFailure("LIVE_PROVIDER_FAILED")
            XCTAssertGreaterThan(fixture.media.mutes, 0, "The first fault must synchronously fence native output")
            XCTAssertEqual(fixture.media.gains, faultDuringGain ? 1 : 0,
                "A fault during start must prevent the later gain request")
            XCTAssertEqual(fixture.direction.diagnosticSnapshot["readinessClosing"], .bool(true))
            let stopped = await fixture.direction.stop()
            XCTAssertNil(stopped, "The first fault leaves receipt cleanup to the owner")
        }
    }
}

@MainActor
private final class DirectionReadinessFixture {
    let runtime = DirectionReadinessRuntime()
    let media = DirectionReadinessMedia()
    let clock = DirectionReadinessClock()
    let failures = DirectionReadinessFailures()
    let direction: CallLiveDirection
    init() {
        let clock = self.clock, failures = self.failures
        direction = CallLiveDirection(runtime: runtime, media: media,
            readiness: LiveReadiness(now: { clock.time }, sleep: { _ in
                clock.ticks += 1; clock.time = Double(clock.ticks) / 100
                clock.onStep?()
                for _ in 0..<8 { await Task.yield() }
            }), failure: { failures.append($0) })
    }
    static func started(_ type: String = "session.started") -> [String: JSONValue] {
        ["type": .string(type), "session": .object(["id": .string("controlled-provider-session")])]
    }
    func start(source: String = "en", target: String = "pl") async throws {
        try await direction.start(credentials: ChatGPTCredentials(accessToken: "controlled-test-token", refreshToken: "", idToken: nil, accountID: "test", savedAt: Date()),
            spec: PromptCatalog.Spec(mode: "lector", sourceLanguage: source, targetLanguage: target, voiceStyle: "neutral",
                prompt: "controlled fixture", baseInstructions: "controlled fixture", initialItems: [], configuration: [:]),
            model: "controlled-model", voice: "controlled-voice",
            input: PromptCatalog.Input(sampleRate: 24_000, frameMs: 20, maximumInputSeconds: 2, maximumInputAgeSeconds: 2))
    }
    func flush() async { for _ in 0..<12 { await Task.yield() } }
    func expectFailure(_ code: String, file: StaticString = #filePath, line: UInt = #line) async {
        do { try await start(); XCTFail("Invalid startup accepted", file: file, line: line) }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, code, file: file, line: line) }
        XCTAssertEqual(failures.values, [code], file: file, line: line)
    }
}
@MainActor
private final class DirectionReadinessClock {
    var time = 0.0, ticks = 0
    var onStep: (() -> Void)?
}
private final class DirectionReadinessFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.withLock { storage } }
    func append(_ value: String) { lock.withLock { storage.append(value) } }
}
@MainActor
private final class DirectionReadinessMedia: MobileMedia {
    nonisolated var lastInputRejectionDetails: String? { nil }
    private var event: (@Sendable ([String: JSONValue]) -> Void)?
    var starts = 0
    var gains = 0, faultDuringStart = false, faultDuringGain = false
    private nonisolated let muteRecords = DirectionReadinessFailures()
    var mutes: Int { muteRecords.values.count }
    let connection: [String: JSONValue] = ["type": .string("connection"), "detail": .string("connected")]
    let channel: [String: JSONValue] = ["type": .string("channel"), "detail": .string("open")]
    var answerEvents: [[String: JSONValue]]
    init() { answerEvents = [connection, channel] }
    func create(capacity: UInt32, maximumAge: Double, event: @escaping @Sendable ([String: JSONValue]) -> Void) async throws {
        self.event = event
        event(["type": .string("offer"), "sdp": .string("controlled-offer")])
        for _ in 0..<8 { await Task.yield() }
    }
    func command(_ values: [String: JSONValue]) async {
        if values["command"]?.string == "answer" {
            for value in answerEvents { event?(value) }
            for _ in 0..<8 { await Task.yield() }
        } else if values["command"]?.string == "start" {
            starts += 1
            if faultDuringStart { payload(["type": .string("error")]) }
            for _ in 0..<8 { await Task.yield() }
        }
    }
    static func data(_ value: [String: JSONValue]) -> [String: JSONValue] {
        ["type": .string("data"), "event": .string(String(decoding: try! JSONEncoder().encode(value), as: UTF8.self))]
    }
    func payload(_ value: [String: JSONValue]) { event?(Self.data(value)) }
    func transcribe(input: String, output: String) {
        payload(["type": .string("conversation.item.input_audio_transcription.completed"), "transcript": .string(input)])
        payload(["type": .string("response.audio_transcript.done"), "transcript": .string(output)])
    }
    func setOutputGain(_ value: Double) async {
        gains += 1
        if faultDuringGain { payload(["type": .string("error")]) }
        for _ in 0..<8 { await Task.yield() }
    }
    nonisolated func append(_ samples: [Float], captureTimestampSeconds: Double?) -> Bool { muteRecords.values.isEmpty }
    nonisolated func muteNow() { muteRecords.append("muted") }
    func close() async {}
    func drainedInput() async -> Bool { true }
}
private actor DirectionReadinessRuntime: MobileRuntime {
    nonisolated let events: AsyncStream<[String: JSONValue]>
    private let continuation: AsyncStream<[String: JSONValue]>.Continuation
    private var identity: [String: JSONValue] = [:]
    private var action: (@Sendable () async -> Void)?
    private(set) var stopRequests = 0
    init() {
        let pair = AsyncStream<[String: JSONValue]>.makeStream()
        events = pair.stream; continuation = pair.continuation
    }
    func setStartAction(_ value: @escaping @Sendable () async -> Void) { action = value }
    func request(_ op: String, _ params: [String: JSONValue], timeout: UInt64) async throws -> [String: JSONValue] {
        if op == "live_start" {
            identity = ["session_id": params["session_id"]!, "epoch_id": params["epoch_id"]!]
            await action?()
            return ["sdp": .string("controlled-answer")]
        }
        if op == "live_stop" { stopRequests += 1; return receipt }
        throw RuntimeFailure(code: "UNEXPECTED_TEST_OPERATION")
    }
    func emitPayload(_ value: [String: JSONValue]) {
        continuation.yield(identity.merging(["event": .string("live_event"), "payload": .object(value)]) { _, next in next })
    }
    func emitReceipt() {
        continuation.yield(identity.merging(["event": .string("live_closed"), "receipt": .object(receipt)]) { _, next in next })
    }
    private var receipt: [String: JSONValue] {
        ["reason": .string("provider_closed"), "providerClosed": .bool(true), "sessionCloseSent": .bool(true),
         "captureComplete": .bool(true), "wireIncomplete": .bool(false), "openTurnCount": .number(0)]
    }
}
