import XCTest
@testable import FielvioPhone

@MainActor
final class CallAudioDeviceLifecycleTests: XCTestCase {
    func testRingbackUsesAnExclusiveLocalSourceAndStopsBeforeDialogue() {
        let playback = CallPCMPlaybackBuffer()
        func render(_ count: Int) -> [Float] {
            var samples = [Float](repeating: .nan, count: count)
            samples.withUnsafeMutableBufferPointer { playback.render(into: $0.baseAddress!, count: $0.count) }
            return samples
        }
        let speech = Data([0, 32])
        playback.setConversationEnabled(false)
        playback.setRinging(true)
        let pulse = render(24_000)
        XCTAssertGreaterThan(pulse.map(abs).max() ?? 0, 0.05)
        XCTAssertLessThan(pulse.map(abs).max() ?? 0, 0.07)
        playback.setRinging(true) // A duplicate ring state does not reset the cadence.
        XCTAssertEqual(render(240), [Float](repeating: 0, count: 240))
        XCTAssertTrue(playback.append(speech)) // A racing speech frame is discarded.
        playback.setRinging(false)
        playback.setConversationEnabled(true)
        XCTAssertEqual(render(1), [0])
        XCTAssertTrue(playback.append(speech))
        XCTAssertEqual(render(1), [0.25])
        playback.setRinging(true)
        playback.stop()
        playback.setRinging(true)
        XCTAssertEqual(render(240), [Float](repeating: 0, count: 240))
    }
    func testStopDuringHeldStartupIsImmediateAndTeardownWaitsForStartup() async throws {
        let engine = ControlledCallAudioEngine(holdStartup: true)
        let device = CallAudioDevice(engine: engine)
        let counts = DeviceCallbackCounts()
        let start = Task {
            try await device.start(microphone: { counts.input($0.count) }, failure: { _ in counts.failure() })
        }
        try await waitForStartup(engine)
        let entered = await engine.snapshot()
        XCTAssertFalse(entered.startedOnMainThread)
        XCTAssertTrue(device.play(Data([0, 32])))
        device.muteNow()
        XCTAssertFalse(device.play(Data([0, 32])), "Stop must fence playback before hardware can finish")
        await engine.emitLateCallbacks()
        XCTAssertEqual(counts.snapshot(), [0, 0])
        let stop = Task { try await device.stop() }
        try await Task.sleep(for: .milliseconds(10))
        let pending = await engine.snapshot()
        XCTAssertEqual(pending.stops, 0, "Teardown cannot race an unfinished start")
        await engine.releaseStartup()
        do { try await start.value; XCTFail("Stopped startup returned success") } catch {}
        try await stop.value
        async let first: Void = device.stop()
        async let second: Void = device.stop()
        _ = try await (first, second)
        await engine.emitLateCallbacks()
        let finished = await engine.snapshot()
        XCTAssertEqual(finished.stops, 1)
        XCTAssertEqual(counts.snapshot(), [0, 0])
        XCTAssertFalse(device.play(Data([0, 32])))
    }

    func testStartupFailureCanBeCleanedWithoutLateMicrophoneOrFailureCallbacks() async throws {
        let engine = ControlledCallAudioEngine(startupFailure: true)
        let device = CallAudioDevice(engine: engine)
        let counts = DeviceCallbackCounts()
        do {
            try await device.start(microphone: { counts.input($0.count) }, failure: { _ in counts.failure() })
            XCTFail("Controlled hardware startup failure was hidden")
        } catch { XCTAssertTrue((error as? RuntimeFailure)?.code == "CONTROLLED_AUDIO_START_FAILED") }
        try await device.stop()
        await engine.emitLateCallbacks()
        let state = await engine.snapshot()
        XCTAssertEqual(state.starts, 1); XCTAssertEqual(state.stops, 1)
        XCTAssertEqual(counts.snapshot(), [0, 0])
    }

    func testFailedLocalStopCanBeRetriedWithoutReopeningAdmissionOrRepeatingSuccessfulStop() async throws {
        let engine = ControlledCallAudioEngine(stopFailures: 1)
        let device = CallAudioDevice(engine: engine)
        let counts = DeviceCallbackCounts()
        try await device.start(microphone: { counts.input($0.count) }, failure: { _ in counts.failure() })
        await engine.emitMicrophone()
        XCTAssertEqual(counts.snapshot(), [3, 0])
        do { try await device.stop(); XCTFail("Controlled teardown failure was hidden") }
        catch { XCTAssertTrue((error as? RuntimeFailure)?.code == "CONTROLLED_AUDIO_STOP_FAILED") }
        device.setMuted(false)
        await engine.emitLateCallbacks()
        XCTAssertFalse(device.play(Data([0, 32])))
        XCTAssertEqual(counts.snapshot(), [3, 0])
        try await device.stop()
        try await device.stop()
        let state = await engine.snapshot()
        XCTAssertEqual(state.starts, 1); XCTAssertEqual(state.stops, 2)
        do {
            try await device.start(microphone: { _ in }, failure: { _ in })
            XCTFail("A stopped device reopened")
        } catch {}
    }

    func testMuteSynchronouslyDropsMicrophoneWhilePreservingFailureReporting() async throws {
        let engine = ControlledCallAudioEngine()
        let device = CallAudioDevice(engine: engine)
        let counts = DeviceCallbackCounts()
        try await device.start(microphone: { counts.input($0.count) }, failure: { _ in counts.failure() })
        device.setMuted(true)
        await engine.emitLateCallbacks()
        XCTAssertEqual(counts.snapshot(), [0, 1])
        device.setMuted(false)
        await engine.emitMicrophone()
        XCTAssertEqual(counts.snapshot(), [3, 1])
        try await device.stop()
    }

    func testConfigurationChangeInvalidatesWarmupWithoutReportingAnActiveCallFailure() throws {
        let counts = DeviceCallbackCounts()
        let abandoned = CallAudioWarmup { _ in counts.failure() }
        abandoned.report(CallAudioWarmup.routeChanged)
        XCTAssertThrowsError(try abandoned.finish(isRunning: false)) {
            XCTAssertEqual(($0 as? RuntimeFailure)?.code, CallAudioWarmup.routeChanged)
        }
        XCTAssertEqual(counts.snapshot(), [0, 0])

        let replacement = CallAudioWarmup { _ in counts.failure() }
        try replacement.finish(isRunning: true)
        abandoned.report(CallAudioWarmup.routeChanged)
        XCTAssertEqual(counts.snapshot(), [0, 0], "A discarded graph cannot stop its replacement")
        replacement.report(CallAudioWarmup.routeChanged)
        XCTAssertEqual(counts.snapshot(), [0, 1], "A route change after warmup reaches the audio recovery owner")
    }

    func testStoppedEngineAndStartupInterruptionCannotPassWarmup() {
        let warmup = CallAudioWarmup { _ in XCTFail("Startup failures belong to the start caller") }
        XCTAssertThrowsError(try warmup.finish(isRunning: false)) {
            XCTAssertEqual(($0 as? RuntimeFailure)?.code, CallAudioWarmup.routeChanged)
        }

        warmup.report("CALL_AUDIO_INTERRUPTED")
        warmup.report(CallAudioWarmup.routeChanged)
        XCTAssertThrowsError(try warmup.finish(isRunning: false)) {
            XCTAssertEqual(($0 as? RuntimeFailure)?.code, "CALL_AUDIO_INTERRUPTED")
        }
    }

    private func waitForStartup(_ engine: ControlledCallAudioEngine) async throws {
        for _ in 0..<100 {
            if await engine.snapshot().starts == 1 { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTFail("Controlled engine did not enter startup")
        throw RuntimeFailure(code: "CONTROLLED_AUDIO_START_TIMEOUT")
    }
}

private final class DeviceCallbackCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var samples = 0, failures = 0
    func input(_ count: Int) { lock.withLock { samples += count } }
    func failure() { lock.withLock { failures += 1 } }
    func snapshot() -> [Int] { lock.withLock { [samples, failures] } }
}

private actor ControlledCallAudioEngine: CallAudioEngineLifecycle {
    struct Snapshot: Sendable { let starts: Int; let stops: Int; let startedOnMainThread: Bool }
    private let holdStartup: Bool, startupFailure: Bool
    private var stopFailures: Int
    private var starts = 0, stops = 0, startedOnMainThread = true
    private var startup: CheckedContinuation<Void, Never>?
    private var microphone: (@Sendable ([Float]) -> Void)?
    private var failure: (@Sendable (String) -> Void)?
    init(holdStartup: Bool = false, startupFailure: Bool = false, stopFailures: Int = 0) {
        self.holdStartup = holdStartup; self.startupFailure = startupFailure; self.stopFailures = stopFailures
    }
    func start(playback: CallPCMPlaybackBuffer, microphone: @escaping @Sendable ([Float]) -> Void,
               failure: @escaping @Sendable (String) -> Void) async throws {
        recordStartupExecutor()
        self.microphone = microphone; self.failure = failure
        if holdStartup { await withCheckedContinuation { startup = $0 } }
        if startupFailure { throw RuntimeFailure(code: "CONTROLLED_AUDIO_START_FAILED") }
    }
    private func recordStartupExecutor() {
        startedOnMainThread = Thread.isMainThread; starts += 1
    }
    func releaseStartup() { startup?.resume(); startup = nil }
    func emitMicrophone() { microphone?([0.1, -0.1, 0.2]) }
    func emitLateCallbacks() { emitMicrophone(); failure?("CONTROLLED_AUDIO_LATE_CALLBACK") }
    func setMuted(_ value: Bool, revision: UInt64) {}
    func stop() throws {
        stops += 1
        if stopFailures > 0 { stopFailures -= 1; throw RuntimeFailure(code: "CONTROLLED_AUDIO_STOP_FAILED") }
    }
    func snapshot() -> Snapshot { Snapshot(starts: starts, stops: stops, startedOnMainThread: startedOnMainThread) }
}
