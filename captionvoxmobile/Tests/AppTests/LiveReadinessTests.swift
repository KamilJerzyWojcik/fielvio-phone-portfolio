import XCTest
#if canImport(FielvioPhone)
@testable import FielvioPhone
#else
@testable import LiveReadinessHarness
#endif

@MainActor
final class LiveReadinessTests: XCTestCase {
    func testReadinessAtFinalSleepBoundaryIsAccepted() async throws {
        let clock = ReadinessClock()
        let ready = clock.make()
        ready.observeConnection(true); ready.observeChannel(true)
        clock.onSleep = { if clock.ticks == 1_500 { ready.observePayload(Self.started, source: .sideband) } }
        try await ready.wait(for: .ready)
        XCTAssertEqual(ready.diagnosticSnapshot["readyWaitOutcome"], .string("ready"))
        XCTAssertEqual(ready.diagnosticSnapshot["readyWaitElapsedMilliseconds"], .number(15_000))
    }
    func testDelayedSchedulerCannotExtendTheDeadline() async {
        let clock = ReadinessClock()
        let ready = clock.make()
        ready.observeConnection(true); ready.observeChannel(true)
        clock.onSleep = { clock.time = 15.001; ready.observePayload(Self.started, source: .sideband) }
        do { try await ready.wait(for: .ready); XCTFail("Readiness after 15 seconds was accepted") }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "LIVE_PROVIDER_START_TIMEOUT") }
        XCTAssertEqual(ready.diagnosticSnapshot["readyWaitOutcome"], .string("timeout"))
        XCTAssertFalse(ready.providerStarted, "A callback after the deadline cannot open admission")
    }
    func testOfferTimeoutHasItsOwnPhaseAndDoesNotConsumeReadyBudget() async throws {
        let clock = ReadinessClock(), readyClock = ReadinessClock()
        let ready = clock.make()
        do { try await ready.wait(for: .offer); XCTFail("Missing offer was accepted") }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "RTC_OFFER_TIMEOUT") }
        XCTAssertEqual(ready.diagnosticSnapshot["offerWaitElapsedMilliseconds"], .number(15_000))
        let other = readyClock.make()
        other.observeOffer(); try await other.wait(for: .offer)
        other.observeConnection(true); other.observeChannel(true)
        other.observePayload(Self.started, source: .dataChannel)
        try await other.wait(for: .ready)
        XCTAssertEqual(other.diagnosticSnapshot["readyWaitElapsedMilliseconds"], .number(0))
    }
    func testEachMissingGateAndMultipleMissingGatesStayMandatory() async {
        for mask in 1...7 {
            let clock = ReadinessClock(), ready = clock.make()
            if mask & 1 == 0 { ready.observeConnection(true) }
            if mask & 2 == 0 { ready.observeChannel(true) }
            if mask & 4 == 0 { ready.observePayload(Self.started, source: .sideband) }
            let expected = [1: "RTC_CONNECTION_TIMEOUT", 2: "RTC_CHANNEL_TIMEOUT", 4: "LIVE_PROVIDER_START_TIMEOUT"][mask] ?? "RTC_READY_TIMEOUT"
            do { try await ready.wait(for: .ready); XCTFail("An incomplete gate set was accepted") }
            catch { XCTAssertEqual((error as? RuntimeFailure)?.code, expected) }
            XCTAssertEqual(ready.diagnosticSnapshot["readyWaitMissingGateMask"], .number(Double(mask)))
        }
    }
    func testStopAndCancellationBeatReadyWithoutReopeningGates() async {
        let clock = ReadinessClock(), ready = clock.make()
        ready.observeConnection(true); ready.observeChannel(true)
        clock.onSleep = { ready.beginClosing(); ready.observePayload(Self.started, source: .sideband) }
        do { try await ready.wait(for: .ready); XCTFail("Stop was ignored") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertFalse(ready.providerStarted)
        XCTAssertEqual(ready.diagnosticSnapshot["readinessStartedAfterClosing"], .number(1))
        let cancelled = ReadinessClock().make()
        cancelled.observeConnection(true); cancelled.observeChannel(true)
        cancelled.observePayload(Self.started, source: .dataChannel)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await cancelled.wait(for: .ready)
        }
        do { try await task.value; XCTFail("Cancellation lost to ready") }
        catch { XCTAssertTrue(error is CancellationError) }
    }
    func testVersionAliasesRequireValidShapeAndCreatedIsOnlyObserved() async throws {
        for kind in ["session.started", "session.updated"] {
            for id: JSONValue? in [nil, .string(""), .number(42)] {
                let ready = ReadinessClock().make()
                var payload: [String: JSONValue] = ["type": .string(kind)]
                if let id { payload["session"] = .object(["id": id]) }
                XCTAssertEqual(ready.observePayload(payload, source: .sideband), .invalid)
                XCTAssertFalse(ready.providerStarted)
            }
            let ready = ReadinessClock().make()
            ready.observeConnection(true); ready.observeChannel(true)
            XCTAssertEqual(ready.observePayload(["type": .string(kind), "session": .object(["id": .string("opaque-provider-id")])], source: .sideband), .ready)
            try await ready.wait(for: .ready)
        }
        let ready = ReadinessClock().make()
        XCTAssertEqual(ready.observePayload(["type": .string("session.created")], source: .dataChannel), .created)
        XCTAssertFalse(ready.providerStarted)
        XCTAssertEqual(ready.diagnosticSnapshot["readinessCreatedBeforeClosing"], .number(1))
    }
    func testOutcomeIsFrozenAndLateCountersContainNoProviderText() async {
        let clock = ReadinessClock(), ready = clock.make()
        ready.observeConnection(true); ready.observeChannel(true)
        do { try await ready.wait(for: .ready) } catch {}
        let outcome = ready.diagnosticSnapshot["readyWaitOutcome"]
        ready.beginClosing()
        ready.observePayload(Self.started, source: .sideband)
        ready.observePayload(["type": .string("PRIVATE_UNKNOWN_TYPE"), "text": .string("PRIVATE_TEXT")], source: .dataChannel)
        ready.observePayload(["type": .string("session.closed")], source: .sideband)
        ready.observePayload(["type": .string("error")], source: .sideband)
        XCTAssertFalse(ready.providerStarted)
        XCTAssertEqual(ready.diagnosticSnapshot["readyWaitOutcome"], outcome)
        XCTAssertEqual(ready.diagnosticSnapshot["readinessClosedAfterClosing"], .number(1))
        XCTAssertEqual(ready.diagnosticSnapshot["readinessErrorAfterClosing"], .number(1))
        let encoded = String(decoding: try! JSONEncoder().encode(ready.diagnosticSnapshot), as: UTF8.self)
        XCTAssertFalse(encoded.contains("PRIVATE")); XCTAssertFalse(encoded.contains("provider-fixture"))
    }
    func testTimeoutFreezesAdmissionBeforeCallerBeginsCleanup() async {
        let clock = ReadinessClock(), ready = clock.make()
        ready.observeConnection(true); ready.observeChannel(true)
        do { try await ready.wait(for: .ready) } catch {}
        // No explicit beginClosing: the failed wait itself owns the fence.
        ready.observePayload(Self.started, source: .sideband)
        XCTAssertFalse(ready.providerStarted)
        XCTAssertEqual(ready.diagnosticSnapshot["readyWaitMissingGateMask"], .number(4))
        XCTAssertEqual(ready.diagnosticSnapshot["readinessStartedAfterClosing"], .number(1))
    }
    private static let started: [String: JSONValue] = ["type": .string("session.started"), "session": .object(["id": .string("provider-fixture")])]
}

@MainActor
private final class ReadinessClock {
    var time = 0.0, ticks = 0
    var onSleep: (() -> Void)?
    func make() -> LiveReadiness {
        LiveReadiness(now: { self.time }, sleep: { _ in
            self.ticks += 1; self.time = Double(self.ticks) / 100
            self.onSleep?()
        })
    }
}
