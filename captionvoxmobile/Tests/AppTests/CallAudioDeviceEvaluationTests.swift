import XCTest
import AVFoundation
@testable import FielvioPhone

/// Explicit local hardware preflight. The real device owns its normal
/// voice-processing engine; microphone samples are counted and discarded.
/// This test never creates a runtime, reads credentials or contacts a carrier.
@MainActor
final class CallAudioDeviceEvaluationTests: XCTestCase {
    /// Independent control for the simulator's native input-node boundary.
    /// This is not a production AEC fallback and never installs a tap or graph.
    func testExplicitlyRequestedBareSimulatorInputNode() async throws {
        guard ProcessInfo.processInfo.environment["CVX_REAL_CALL_AUDIO_CONTROL"] == "1" else {
            throw XCTSkip("Bare audio control requires an independent explicit opt-in run.")
        }
        #if !targetEnvironment(simulator)
        throw XCTSkip("Bare audio control is restricted to the simulator.")
        #else
        executionTimeAllowance = 30
        let probe = BareSimulatorAudioProbe()
        var result: [String: Any] = ["inputFormatAvailable": false, "tapInstalled": false,
            "graphConnected": false, "voiceProcessingEnabled": false, "engineStarted": false,
            "microphoneSamplesRetained": false, "networkUsed": false]
        do {
            guard await AVAudioApplication.requestRecordPermission() else {
                throw RuntimeFailure(code: "CALL_MICROPHONE_PERMISSION_DENIED")
            }
            let format = try await probe.readInputFormat()
            result["inputSampleRate"] = format.sampleRate
            result["inputChannels"] = format.channels
            result["currentInputPortCount"] = format.route.currentInputPortCount
            result["currentOutputPortCount"] = format.route.currentOutputPortCount
            result["availableInputPortCount"] = format.route.availableInputPortCount
            result["inputPortTypes"] = format.route.inputPortTypes
            result["outputPortTypes"] = format.route.outputPortTypes
            result["inputFormatAvailable"] = format.sampleRate > 0 && format.channels > 0
        } catch {
            result["error"] = CallAudioDeviceEvaluationCounters.safeCode((error as? RuntimeFailure)?.code ?? "BARE_AUDIO_CONTROL_FAILED")
        }
        do { try await probe.stop(); result["sessionDeactivated"] = true }
        catch { result["sessionDeactivated"] = false; result["error"] = "BARE_AUDIO_CONTROL_STOP_FAILED" }
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Bare-simulator-audio-control"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertNil(result["error"], "The bare native input control failed; see safe metadata.")
        XCTAssertTrue(result["inputFormatAvailable"] as? Bool == true)
        #endif
    }

    func testExplicitlyRequestedCallAudioDevice() async throws {
        // Check opt-in and platform before creating or preparing an audio device.
        guard ProcessInfo.processInfo.environment["CVX_REAL_CALL_AUDIO_DEVICE"] == "1" else {
            throw XCTSkip("Call audio hardware evaluation requires an explicit opt-in run.")
        }
        #if targetEnvironment(simulator)
        let platform = "iOS_simulator"
        #else
        let platform = "iPhone"
        #endif
        executionTimeAllowance = 30
        let started = ProcessInfo.processInfo.systemUptime
        let device = CallAudioDevice()
        let counters = CallAudioDeviceEvaluationCounters()
        var result: [String: Any] = ["status": "TECHNICAL_FAILURE", "platform": platform,
            "microphoneSamplesRetained": false, "playback": "silence_only", "networkUsed": false,
            "authUsed": false, "echoCancellationQuality": "NOT_EVALUATED"]
        var prepared = false, engineStarted = false, finished = false, stopped = false
        var silenceFrames = 0, silenceSamples = 0
        do {
            // The normal system permission prompt may be accepted by the user.
            try await device.prepare()
            prepared = true
            try Task.checkCancellation()
            try await device.start(microphone: { samples in counters.received(count: samples.count) },
                             failure: { counters.failed($0) })
            engineStarted = true
            let running = ProcessInfo.processInfo.systemUptime
            // One 20 ms mono PCM16/24k packet per tick, at most two seconds.
            // No nonzero audio is rendered, and no captured sample is retained.
            let silence = Data(repeating: 0, count: 480 * 2)
            while ProcessInfo.processInfo.systemUptime - running < 2 {
                try Task.checkCancellation()
                if let failure = counters.snapshot().failures.first { throw RuntimeFailure(code: failure) }
                guard device.play(silence) else { throw RuntimeFailure(code: "CALL_PLAYBACK_OVERFLOW") }
                silenceFrames += 1; silenceSamples += 480
                try await Task.sleep(for: .milliseconds(20))
            }
            finished = true
            result["engineRunningSeconds"] = ProcessInfo.processInfo.systemUptime - running
        } catch {
            result["error"] = CallAudioDeviceEvaluationCounters.safeCode((error as? RuntimeFailure)?.code ?? "CALL_AUDIO_DEVICE_FAILED")
        }

        // Always silence and stop the actual engine, including preparation/start
        // failures. Provider and carrier cleanup are intentionally absent.
        device.muteNow()
        do { try await device.stop(); stopped = true }
        catch { result["cleanupError"] = "CALL_AUDIO_STOP_FAILED" }
        let afterStop = counters.snapshot()
        try? await Task.sleep(for: .milliseconds(200))
        let final = counters.snapshot()
        result["permissionPrepared"] = prepared
        result["engineStarted"] = engineStarted
        result["runFinished"] = finished
        result["engineStopped"] = stopped
        result["inputFrames"] = final.frames
        result["inputSamples"] = final.samples
        result["inputCallbacksAfterStop"] = final.frames - afterStop.frames
        result["silenceFramesSubmitted"] = silenceFrames
        result["silenceSamplesSubmitted"] = silenceSamples
        result["callbackFailures"] = final.failures
        result["seconds"] = ProcessInfo.processInfo.systemUptime - started
        if result["error"] == nil {
            if let failure = final.failures.first { result["error"] = failure }
            else if !finished || !stopped || final.frames == 0 || final.samples == 0 { result["error"] = "CALL_AUDIO_INPUT_MISSING" }
            else { result["status"] = "LOCAL_AUDIO_STARTED_AND_STOPPED" }
        }
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Call-audio-device-preflight"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertNil(result["error"], "Call audio preflight failed: \(result["error"] as? String ?? "UNKNOWN"). See count-only metadata.")
        XCTAssertTrue(stopped, "The local audio engine did not stop cleanly.")
        XCTAssertGreaterThan(final.frames, 0, "The real microphone path did not deliver frames.")
        XCTAssertGreaterThan(final.samples, 0, "The real microphone path did not deliver samples.")
        XCTAssertTrue(final.failures.isEmpty, "The audio device reported a startup or route failure.")
        XCTAssertEqual(final.frames, afterStop.frames, "No microphone callbacks may escape after Stop.")
    }
}

private actor BareSimulatorAudioProbe {
    struct Route: Codable, Sendable {
        let currentInputPortCount: Int, currentOutputPortCount: Int, availableInputPortCount: Int
        let inputPortTypes: [String], outputPortTypes: [String]
    }
    struct InputFormat: Sendable { let sampleRate: Double; let channels: UInt32; let route: Route }
    private var engine: AVAudioEngine?
    private var active = false
    func readInputFormat() throws -> InputFormat {
        // Fixed stage names survive a native abort without exposing audio or
        // identifiers. No production code gains diagnostic logging.
        mark("ACTIVATING_SESSION")
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)
        active = true
        mark("SESSION_ACTIVE")
        let knownPorts: Set<String> = [AVAudioSession.Port.builtInMic, .builtInSpeaker, .builtInReceiver,
            .headsetMic, .headphones, .bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .usbAudio,
            .lineIn, .lineOut, .carAudio, .airPlay, .HDMI].map(\.rawValue).reduce(into: []) { $0.insert($1) }
        func portType(_ port: AVAudioSessionPortDescription) -> String {
            knownPorts.contains(port.portType.rawValue) ? port.portType.rawValue : "other"
        }
        let route = Route(currentInputPortCount: session.currentRoute.inputs.count,
            currentOutputPortCount: session.currentRoute.outputs.count, availableInputPortCount: session.availableInputs?.count ?? 0,
            inputPortTypes: session.currentRoute.inputs.map(portType), outputPortTypes: session.currentRoute.outputs.map(portType))
        if let data = try? JSONEncoder().encode(route) {
            FileHandle.standardError.write(Data("BARE_SIMULATOR_AUDIO_ROUTE ".utf8) + data + Data("\n".utf8))
        }
        let engine = AVAudioEngine(); self.engine = engine
        mark("READING_INPUT_NODE")
        let format = engine.inputNode.inputFormat(forBus: 0)
        mark("INPUT_FORMAT_READY")
        return InputFormat(sampleRate: format.sampleRate, channels: format.channelCount, route: route)
    }
    func stop() throws {
        engine?.stop(); engine = nil
        if active { try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation); active = false }
    }
    private func mark(_ stage: String) {
        FileHandle.standardError.write(Data("BARE_SIMULATOR_AUDIO_CONTROL_\(stage)\n".utf8))
    }
}

private final class CallAudioDeviceEvaluationCounters: @unchecked Sendable {
    struct Snapshot { let frames: Int; let samples: Int; let failures: [String] }
    private let lock = NSLock()
    private var frames = 0, samples = 0
    private var failures: [String] = []
    func received(count: Int) {
        lock.withLock { frames += 1; samples += count }
    }
    func failed(_ value: String) {
        lock.withLock {
            let code = Self.safeCode(value)
            if failures.count < 16, !failures.contains(code) { failures.append(code) }
        }
    }
    func snapshot() -> Snapshot { lock.withLock { Snapshot(frames: frames, samples: samples, failures: failures) } }
    static func safeCode(_ code: String) -> String {
        code.range(of: "^[A-Z][A-Z0-9_]{0,79}$", options: .regularExpression) != nil ? code : "CALL_AUDIO_DEVICE_FAILED"
    }
}
