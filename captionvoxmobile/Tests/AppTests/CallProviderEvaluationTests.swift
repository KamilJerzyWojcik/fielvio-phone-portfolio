import XCTest
import AVFoundation
@testable import FielvioPhone

/// Explicit account evaluations without a carrier or separate API credentials.
/// The simulator evaluation uses only synthetic audio and a counting output.
/// Optional Documents/CaptionVoxCallEvaluation/run.json contains
/// {"localFixture":"local-en.wav","remoteFixture":"remote-pl.wav","preInputIdleSeconds":20}.
/// Both fixtures must be synthetic mono 24 kHz audio, at most eight seconds each.
/// The optional idle duration is 0...20 seconds, defaulting to zero.
@MainActor
final class CallProviderEvaluationTests: XCTestCase {
    private struct Fixtures: Decodable {
        let localFixture: String
        let remoteFixture: String
        let preInputIdleSeconds: Double

        private enum CodingKeys: String, CodingKey { case localFixture, remoteFixture, preInputIdleSeconds }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            localFixture = try container.decode(String.self, forKey: .localFixture)
            remoteFixture = try container.decode(String.self, forKey: .remoteFixture)
            preInputIdleSeconds = container.contains(.preInputIdleSeconds)
                ? try container.decode(Double.self, forKey: .preInputIdleSeconds) : 0
            guard preInputIdleSeconds.isFinite, (0...20).contains(preInputIdleSeconds) else {
                throw RuntimeFailure(code: "INVALID_EVALUATION_IDLE")
            }
        }
    }

    func testPreInputIdleManifestDefaultsToZeroAndPreservesBoundedValues() throws {
        let base = "\"localFixture\":\"local.wav\",\"remoteFixture\":\"remote.wav\""
        let omitted = try JSONDecoder().decode(Fixtures.self, from: Data("{\(base)}".utf8))
        XCTAssertEqual(omitted.preInputIdleSeconds, 0)
        for value in [0.0, 0.25, 20.0] {
            let data = Data("{\(base),\"preInputIdleSeconds\":\(value)}".utf8)
            XCTAssertEqual(try JSONDecoder().decode(Fixtures.self, from: data).preInputIdleSeconds, value)
        }
    }

    func testPreInputIdleManifestRejectsOutOfRangeAndNonNumericValues() throws {
        for value in ["-0.01", "20.01", "1e309", "true", "null", "\"20\"", "{}", "[]"] {
            let data = Data("{\"localFixture\":\"local.wav\",\"remoteFixture\":\"remote.wav\",\"preInputIdleSeconds\":\(value)}".utf8)
            XCTAssertThrowsError(try JSONDecoder().decode(Fixtures.self, from: data), value)
        }
    }

    func testPreInputIdleChecksFailureAndCancellationBeforeInput() async throws {
        let failures = CallEvaluationFailure()
        var elapsed = -1.0
        try await waitBeforeInput(seconds: 0.02, failures: failures) { elapsed = $0 }
        XCTAssertGreaterThanOrEqual(elapsed, 0.02)
        XCTAssertLessThan(elapsed, 1)

        failures.record("SIDEBAND_CONNECT_FAILED")
        do {
            try await waitBeforeInput(seconds: 0, failures: failures) { _ in }
            XCTFail("Even zero idle must preserve an already reported provider failure")
        } catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "SIDEBAND_CONNECT_FAILED") }

        let duringIdle = CallEvaluationFailure()
        let failureTask = Task { @MainActor in
            try await Task.sleep(for: .milliseconds(10))
            duringIdle.record("LIVE_CLOSED_UNEXPECTEDLY")
        }
        do {
            try await waitBeforeInput(seconds: 20, failures: duringIdle) { elapsed = $0 }
            XCTFail("A failed provider must end the idle before input becomes connected")
        } catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "LIVE_CLOSED_UNEXPECTEDLY") }
        _ = await failureTask.result
        XCTAssertLessThan(elapsed, 1)

        let cancelled = Task { @MainActor in
            try await waitBeforeInput(seconds: 20, failures: CallEvaluationFailure()) { elapsed = $0 }
        }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled idle was accepted") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertLessThan(elapsed, 1)
    }

    func testExplicitlyRequestedDeviceStartupWithoutDialing() async throws {
        guard ProcessInfo.processInfo.environment["CVX_REAL_CALL_DEVICE_STARTUP"] == "1" else {
            throw XCTSkip("Real device and provider startup requires an explicit opt-in run.")
        }
        #if targetEnvironment(simulator)
        throw XCTSkip("This preflight uses the physical iPhone audio path.")
        #else
        executionTimeAllowance = 100
        let runtime = RuntimeClient()
        let authentication = MobileAuthentication(runtime: runtime, credentials: CredentialStore(),
            authBrowser: CallEvaluationNoLoginBrowser(), waitForAuthConfirmation: {}, runtimeAvailable: true)
        let failures = CallEvaluationFailure()
        var bridge: CallTranslationBridge?
        do {
            guard RuntimeClient.isAvailable, NativeMedia.isAvailable else { throw RuntimeFailure(code: "NATIVE_UNAVAILABLE") }
            let catalog = try MobileResources.read("prompts", as: PromptCatalog.self)
            try authentication.restore()
            guard authentication.signedIn else { throw RuntimeFailure(code: "AUTH_REQUIRED") }
            let call = CallTranslationBridge(credentials: { try await authentication.freshCredentials() }, catalog: catalog)
            bridge = call
            // No gateway exists in this probe and admission stays closed.
            try await call.start(source: "pl", target: "en", voice: catalog.defaults.voice,
                onOutgoing: { _ in failures.record("UNEXPECTED_CALL_OUTPUT") },
                onFailure: { failures.record($0) })
        } catch {
            failures.record(LiveStartEvidence.safeFailureCode(error))
        }
        let closure = await bridge?.stop()
        await runtime.shutdown()
        XCTAssertNil(failures.value, "Device and dual provider start failed: \(failures.value ?? "UNKNOWN")")
        XCTAssertNil(closure, "Provider or local audio teardown failed: \(closure ?? "UNKNOWN")")
        #endif
    }

    func testExplicitlyRequestedDualRealProviderSession() async throws {
        // This guard must precede even Keychain reads and runtime creation.
        guard ProcessInfo.processInfo.environment["CVX_REAL_CALL_EVALUATION"] == "1" else {
            throw XCTSkip("Real call evaluation requires an explicit opt-in run.")
        }
        #if !targetEnvironment(simulator)
        throw XCTSkip("This synthetic evaluation is restricted to the simulator.")
        #else
        executionTimeAllowance = 90
        let started = ProcessInfo.processInfo.systemUptime
        let operationBudgetSeconds = 50.0
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CaptionVoxCallEvaluation", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let output = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var result: [String: Any] = ["status": "TECHNICAL_FAILURE", "source": "en", "target": "pl",
            "model": "gpt-live-1-codex", "input": "synthetic_only", "carrierConnected": false,
            "microphoneUsed": false, "audiblePlayback": false, "semanticAcceptance": "NOT_EVALUATED",
            "startedUTC": ISO8601DateFormatter().string(from: Date())]
        let outgoing = CallEvaluationPCM(), incoming = CallEvaluationPCM()
        let decoded = [CallEvaluationPCM(), CallEvaluationPCM()]
        var directionCount = 0
        var decodedBeforeInput = decoded.map { $0.snapshot() }
        let failures = CallEvaluationFailure()
        let audio = CallEvaluationAudio(output: incoming)
        var bridge: CallTranslationBridge?
        var authRuntime: RuntimeClient?
        var dualReady = false, finishedInput = false
        var sentLocal = 0, sentRemote = 0, maximumPacingLag = 0.0
        var actualPreInputIdleSeconds = 0.0

        do {
            guard RuntimeClient.isAvailable, NativeMedia.isAvailable else { throw RuntimeFailure(code: "NATIVE_UNAVAILABLE") }
            let catalog = try MobileResources.read("prompts", as: PromptCatalog.self)
            guard catalog.defaults.model == "gpt-live-1-codex" else { throw RuntimeFailure(code: "EVALUATION_MODEL_CHANGED") }
            let manifest = folder.appendingPathComponent("run.json")
            let speechTrial = FileManager.default.fileExists(atPath: manifest.path)
            let local: [Float], remote: [Float], preInputIdleSeconds: Double
            if speechTrial {
                let fixtures = try JSONDecoder().decode(Fixtures.self, from: Data(contentsOf: manifest))
                local = try samples(fixtures.localFixture, in: folder)
                remote = try samples(fixtures.remoteFixture, in: folder)
                preInputIdleSeconds = fixtures.preInputIdleSeconds
            } else {
                local = Array(repeating: 0, count: 24_000)
                remote = local
                preInputIdleSeconds = 0
            }
            result["mode"] = speechTrial ? "SYNTHETIC_BIDIRECTIONAL_AUDIO" : "DUAL_READY_STOP_PROBE"
            result["localFixtureSamples"] = local.count
            result["remoteFixtureSamples"] = remote.count
            result["requestedPreInputIdleSeconds"] = preInputIdleSeconds

            let runtime = RuntimeClient()
            authRuntime = runtime
            // Reuse the production restore/refresh owner. Login itself happens
            // normally in the app beforehand; no credentials enter test artifacts.
            let authentication = MobileAuthentication(runtime: runtime, credentials: CredentialStore(),
                authBrowser: CallEvaluationNoLoginBrowser(), waitForAuthConfirmation: {}, runtimeAvailable: true)
            try authentication.restore()
            guard authentication.signedIn else { throw RuntimeFailure(code: "SIMULATOR_LOGIN_REQUIRED") }
            let call = CallTranslationBridge(credentials: { try await authentication.freshCredentials() },
                catalog: catalog, directionFactory: { deliver, failure in
                    let capture = decoded[directionCount]
                    directionCount += 1
                    return CallLiveDirection(output: { pcm in _ = capture.append(pcm); deliver(pcm) }, failure: failure)
                }, audioFactory: { audio })
            bridge = call
            guard ProcessInfo.processInfo.systemUptime - started < operationBudgetSeconds else {
                throw RuntimeFailure(code: "EVALUATION_DEADLINE")
            }
            let operation = Task { @MainActor in
                try await call.start(source: "en", target: "pl", voice: catalog.defaults.voice,
                    onOutgoing: { _ = outgoing.append($0) }, onFailure: { failures.record($0) })
                dualReady = true
                result["readyAfterSeconds"] = ProcessInfo.processInfo.systemUptime - started
                try await waitBeforeInput(seconds: preInputIdleSeconds, failures: failures) {
                    actualPreInputIdleSeconds = $0
                }
                decodedBeforeInput = decoded.map { $0.snapshot() }
                call.setConnected(true)
                while !audio.started {
                    try Task.checkCancellation()
                    if let failure = failures.value { throw RuntimeFailure(code: failure) }
                    try await Task.sleep(for: .milliseconds(1))
                }
                // Each lane has its own synthetic language. Pad only with silence;
                // keep 20 ms pacing instead of flushing a whole fixture at once.
                let frames = (max(local.count, remote.count) + 479) / 480 + (speechTrial ? 300 : 0)
                var deadline = ProcessInfo.processInfo.systemUptime
                for frame in 0..<frames {
                    try Task.checkCancellation()
                    if let failure = failures.value { throw RuntimeFailure(code: failure) }
                    let remaining = deadline - ProcessInfo.processInfo.systemUptime
                    if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
                    try Task.checkCancellation()
                    let now = ProcessInfo.processInfo.systemUptime
                    maximumPacingLag = max(maximumPacingLag, now - deadline)
                    if now - deadline > 0.08 { deadline = now }
                    let offset = frame * 480
                    let localFrame = chunk(local, at: offset), remoteFrame = chunk(remote, at: offset)
                    audio.emit(localFrame)
                    call.receiveRemotePCM(pcm16(remoteFrame))
                    sentLocal += localFrame.count; sentRemote += remoteFrame.count
                    deadline += 0.02
                }
                finishedInput = true
            }
            // The measured 17s setup + 20s idle + 5.2s fixture + 6s tail needs
            // about 48.2s. Allow 50s without shortening input or its tail; the
            // remaining 40s covers the production 35s close, drain and destruction.
            let watchdog = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(max(0, operationBudgetSeconds - (ProcessInfo.processInfo.systemUptime - started)))) }
                catch { return }
                failures.record("EVALUATION_DEADLINE")
                call.muteNow()
                operation.cancel()
            }
            let operationResult = await operation.result
            watchdog.cancel()
            try operationResult.get()
            if let failure = failures.value { throw RuntimeFailure(code: failure) }
        } catch {
            result["operationError"] = LiveStartEvidence.safeFailureCode(error)
            result["error"] = failures.value ?? CallEvaluationFailure.safeCode((error as? RuntimeFailure)?.code ?? "EVALUATION_FAILED")
        }

        // The synchronous fence is checked before asynchronous provider closure.
        bridge?.muteNow()
        let fencedOutgoing = outgoing.snapshot(), fencedIncoming = incoming.snapshot()
        audio.emit(Array(repeating: 0.25, count: 480))
        bridge?.receiveRemotePCM(pcm16(Array(repeating: -0.25, count: 480)))
        let closeError = await bridge?.stop()
        if let bridge {
            result["directions"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(bridge.diagnosticSnapshot))
        }
        await authRuntime?.shutdown()
        try? await Task.sleep(for: .milliseconds(200))
        let finalOutgoing = outgoing.snapshot(), finalIncoming = incoming.snapshot()
        let decodedFinal = decoded.map { $0.snapshot() }
        let decodedSpeech = zip(decodedFinal, decodedBeforeInput).map { current, baseline in current.nonzero - baseline.nonzero }
        let fenceHeld = fencedOutgoing.frames == finalOutgoing.frames && fencedIncoming.frames == finalIncoming.frames
        result["dualReady"] = dualReady
        result["inputFinished"] = finishedInput
        result["actualPreInputIdleSeconds"] = actualPreInputIdleSeconds
        result["localSubmittedSamples"] = sentLocal
        result["remoteSubmittedSamples"] = sentRemote
        result["maximumPacingLagSeconds"] = maximumPacingLag
        result["outputAfterStop"] = !fenceHeld
        result["providerClosureConfirmed"] = bridge != nil && closeError == nil
        result["outgoing"] = finalOutgoing.statistics
        result["incoming"] = finalIncoming.statistics
        result["outgoingTranslatedNonzeroSamples"] = decodedSpeech[0]
        result["incomingTranslatedNonzeroSamples"] = decodedSpeech[1]
        if let closeError { result["cleanupError"] = CallEvaluationFailure.safeCode(closeError) }
        if result["error"] == nil {
            if !dualReady || !finishedInput || !fenceHeld || closeError != nil || outgoing.overflowed || incoming.overflowed {
                result["error"] = "INCOMPLETE_EVALUATION"
            } else if result["mode"] as? String == "SYNTHETIC_BIDIRECTIONAL_AUDIO",
                      (decodedSpeech.contains(0) || decoded.contains(where: { $0.overflowed })) {
                result["error"] = "BIDIRECTIONAL_AUDIO_MISSING"
            } else {
                result["status"] = result["mode"] as? String == "DUAL_READY_STOP_PROBE"
                    ? "DUAL_READY_AND_CLOSED" : "BIDIRECTIONAL_AUDIO_AND_CLOSED"
            }
        }
        // Raw PCM remains private in the simulator, never an XCTest attachment.
        try Data(decodedFinal[0].pcm.dropFirst(decodedBeforeInput[0].pcm.count))
            .write(to: output.appendingPathComponent("outgoing-pl.pcm"), options: .atomic)
        try Data(decodedFinal[1].pcm.dropFirst(decodedBeforeInput[1].pcm.count))
            .write(to: output.appendingPathComponent("incoming-en.pcm"), options: .atomic)
        result["seconds"] = ProcessInfo.processInfo.systemUptime - started
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("results.json"), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Dual-live-session-evaluation"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertNil(result["error"], "Real call evaluation failed: \(result["error"] as? String ?? "UNKNOWN"). See safe result attachment.")
        XCTAssertNil(closeError, "Provider cleanup was not confirmed.")
        XCTAssertTrue(fenceHeld, "Audio escaped the Stop fence.")
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 90)
        #endif
    }

    private func waitBeforeInput(seconds: Double, failures: CallEvaluationFailure,
                                 reportElapsed: (Double) -> Void) async throws {
        let started = ProcessInfo.processInfo.systemUptime
        defer { reportElapsed(ProcessInfo.processInfo.systemUptime - started) }
        while true {
            try Task.checkCancellation()
            if let failure = failures.value { throw RuntimeFailure(code: failure) }
            let remaining = seconds - (ProcessInfo.processInfo.systemUptime - started)
            guard remaining > 0 else { return }
            try await Task.sleep(for: .seconds(min(remaining, 0.05)))
        }
    }

    private func samples(_ name: String, in folder: URL) throws -> [Float] {
        guard !name.isEmpty, name == (name as NSString).lastPathComponent, name.hasSuffix(".wav") else {
            throw RuntimeFailure(code: "INVALID_EVALUATION_FIXTURE")
        }
        let file = try AVAudioFile(forReading: folder.appendingPathComponent(name))
        guard file.processingFormat.sampleRate == 24_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= 8 * 24_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw RuntimeFailure(code: "INVALID_EVALUATION_AUDIO")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { throw RuntimeFailure(code: "EMPTY_EVALUATION_AUDIO") }
        let values = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        guard values.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw RuntimeFailure(code: "INVALID_EVALUATION_AUDIO") }
        return values
    }
    private func chunk(_ values: [Float], at offset: Int) -> [Float] {
        var frame = offset < values.count ? Array(values[offset..<min(values.count, offset + 480)]) : []
        frame += repeatElement(0, count: 480 - frame.count)
        return frame
    }
    private func pcm16(_ values: [Float]) -> Data {
        var pcm = Data(capacity: values.count * 2)
        for value in values {
            let bits = UInt16(bitPattern: Int16(max(-32_768, min(32_767, Int((value * 32_768).rounded())))))
            pcm.append(UInt8(truncatingIfNeeded: bits)); pcm.append(UInt8(truncatingIfNeeded: bits >> 8))
        }
        return pcm
    }
}

private final class CallEvaluationPCM: @unchecked Sendable {
    struct Snapshot {
        let pcm: Data, frames: Int, nonzero: Int, peak: Int
        var statistics: [String: Int] { ["frames": frames, "samples": pcm.count / 2, "nonzeroSamples": nonzero, "peakPCM16": peak] }
    }
    private let lock = NSLock()
    private var pcm = Data(), frames = 0, nonzero = 0, peak = 0, overflow = false
    var overflowed: Bool { lock.withLock { overflow } }
    func append(_ data: Data) -> Bool {
        lock.withLock {
            guard data.count % 2 == 0, pcm.count + data.count <= 4_320_000 else { overflow = true; return false }
            frames += 1; pcm.append(data)
            data.withUnsafeBytes { bytes in
                for offset in stride(from: 0, to: bytes.count, by: 2) {
                    let sample = Int(Int16(bitPattern: UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8))
                    if sample != 0 { nonzero += 1 }; peak = max(peak, abs(sample))
                }
            }
            return true
        }
    }
    func snapshot() -> Snapshot { lock.withLock { Snapshot(pcm: pcm, frames: frames, nonzero: nonzero, peak: peak) } }
}

private final class CallEvaluationFailure: @unchecked Sendable {
    private let lock = NSLock()
    private var code: String?
    var value: String? { lock.withLock { code } }
    func record(_ value: String) { lock.withLock { if code == nil { code = Self.safeCode(value) } } }
    static func safeCode(_ code: String) -> String {
        code.range(of: "^[A-Z][A-Z0-9_]{0,79}$", options: .regularExpression) != nil ? code : "EVALUATION_FAILED"
    }
}

@MainActor
private final class CallEvaluationAudio: CallAudioIO {
    private nonisolated let output: CallEvaluationPCM
    private var microphone: (@Sendable ([Float]) -> Void)?
    private(set) var started = false
    init(output: CallEvaluationPCM) { self.output = output }
    func prepare() async throws {}
    func start(microphone: @escaping @Sendable ([Float]) -> Void, failure: @escaping @Sendable (String) -> Void) throws {
        self.microphone = microphone; started = true
    }
    nonisolated func play(_ pcm16LE24k: Data) -> Bool { output.append(pcm16LE24k) }
    // Keep the callback for a deliberately late-input probe: production bridge
    // admission, rather than a second test-only gate, must suppress it after Stop.
    func emit(_ samples: [Float]) { microphone?(samples) }
    func setMuted(_ value: Bool) {}
    func muteNow() {}
    func stop() throws {}
}

@MainActor
private final class CallEvaluationNoLoginBrowser: MobileAuthBrowser {
    func open(_ url: URL, completion: @escaping @MainActor (MobileAuthBrowserOutcome) -> Void) -> Bool { false }
    func close() {}
}
