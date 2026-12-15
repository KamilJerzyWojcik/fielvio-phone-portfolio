import XCTest
import AVFoundation
import Darwin
@testable import FielvioPhone

/// A single explicitly authorized carrier call. Production authentication,
/// translation directions, CallModel and carrier transport remain unchanged.
/// Only local audio hardware is replaced with a paced synthetic caller fixture.
@MainActor
final class CallCarrierEvaluationTests: XCTestCase {
    func testExplicitlyAuthorizedSingleCarrierCall() async throws {
        // No Keychain, runtime, network or hardware access precedes this guard.
        guard ProcessInfo.processInfo.environment["CVX_REAL_CALL_CARRIER"] == "1" else {
            throw XCTSkip("A carrier evaluation requires explicit one-call authorization.")
        }
        #if !targetEnvironment(simulator)
        throw XCTSkip("This synthetic caller evaluation is simulator-only.")
        #else
        executionTimeAllowance = 180
        let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CaptionVoxCallCarrierEvaluation", isDirectory: true)
        // Claim is permanent, including after a crash, failed prerequisite or
        // uncertain dial. Never remove it or retry this evaluation automatically.
        let authorization: CarrierEvaluationAuthorization
        do { authorization = try CarrierEvaluationAuthorization.consume(in: folder) }
        catch { XCTFail("Carrier authorization was rejected; no call was started."); return }

        let began = ProcessInfo.processInfo.systemUptime
        let output = folder.appendingPathComponent("result", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        var result: [String: Any] = ["status": "TECHNICAL_FAILURE", "source": "en", "target": "pl",
            "model": "gpt-live-1-codex", "authorizationConsumed": true, "gatewayLimitsVerified": true,
            "microphoneUsed": false, "audibleLocalPlayback": false, "input": "synthetic_only",
            "semanticAcceptance": "NOT_EVALUATED", "startRequests": 0, "answerConfirmed": false,
            "maximumConnectedSeconds": authorization.connectedObservationSeconds,
            "maximumAuthorizedCarrierSeconds": authorization.maxDurationSeconds,
            "maximumAuthorizedBudgetUSD": authorization.maxBudgetUSD]
        let incoming = CarrierEvaluationPCM()
        let decoded = [CarrierEvaluationPCM(), CarrierEvaluationPCM()]
        let audio = CarrierEvaluationAudio(output: incoming)
        var model: CallModel?, bridge: CallTranslationBridge?, transport: CallGatewayTransport?
        var authRuntime: RuntimeClient?
        var watchdog: Task<Void, Never>?
        var connectedAt: Double?, fixtureFinished = false, closingFixtureFinished = false, submitted = 0, gatewayCreations = 0
        var localStopRequested = false, deadlineReached = false
        var directionCount = 0
        var decodedAtAnswer = decoded.map { $0.snapshot() }
        let defaultsName = "CaptionVoxCarrierEvaluation." + UUID().uuidString
        let defaults = UserDefaults(suiteName: defaultsName)!
        defer { defaults.removePersistentDomain(forName: defaultsName) }

        do {
            let fixture = try readFixture(authorization.fixture, in: folder)
            let closingFixture = try readFixture(authorization.closingFixture, in: folder)
            // Leave time for the recipient to answer and for the translated
            // farewell to be played before the app ends the test call.
            let closingOffset = ((authorization.connectedObservationSeconds - 8) * 24_000 - closingFixture.count) / 480 * 480
            guard closingOffset >= fixture.count + 8 * 24_000 else { throw RuntimeFailure(code: "CARRIER_FIXTURES_EXCEED_WINDOW") }
            result["fixtureSamples"] = fixture.count
            result["closingFixtureSamples"] = closingFixture.count
            guard RuntimeClient.isAvailable, NativeMedia.isAvailable else { throw RuntimeFailure(code: "NATIVE_UNAVAILABLE") }
            let catalog = try MobileResources.read("prompts", as: PromptCatalog.self)
            guard catalog.defaults.model == "gpt-live-1-codex" else { throw RuntimeFailure(code: "EVALUATION_MODEL_CHANGED") }
            // Read the real saved gateway only after permanently claiming the run.
            let storage = CallServiceCredentials()
            guard let configuration = try storage.load() else { throw RuntimeFailure(code: "SAVED_GATEWAY_REQUIRED") }
            try await CallGatewayTransport.verify(configuration)
            let runtime = RuntimeClient(); authRuntime = runtime
            let authentication = MobileAuthentication(runtime: runtime, credentials: CredentialStore(),
                authBrowser: CarrierEvaluationNoLoginBrowser(), waitForAuthConfirmation: {}, runtimeAvailable: true)
            try authentication.restore()
            guard authentication.signedIn else { throw RuntimeFailure(code: "SIMULATOR_LOGIN_REQUIRED") }
            let translation = CallTranslationBridge(credentials: { try await authentication.freshCredentials() },
                catalog: catalog, directionFactory: { deliver, failure in
                    // Record provider output before mixing, so quiet original speech
                    // cannot satisfy either direction's translation assertion.
                    let capture = decoded[directionCount]
                    directionCount += 1
                    return CallLiveDirection(output: { pcm in _ = capture.append(pcm); deliver(pcm) }, failure: failure)
                }, audioFactory: { audio })
            bridge = translation
            let gateway = CallGatewayTransport(); transport = gateway
            let call = CallModel(storage: storage, defaults: defaults, gatewayFactory: {
                gatewayCreations += 1
                return gateway
            })
            model = call
            guard call.isConfigured, call.hasSavedAccessCode else { throw RuntimeFailure(code: "SAVED_GATEWAY_REQUIRED") }
            call.setSupportedLanguages(["en", "pl"])
            call.selectSourceLanguage("en"); call.selectTargetLanguage("pl")
            call.setDestination(number: authorization.number, displayName: nil)
            // Consent exists only in this opt-in adapter after the private,
            // validated authorization was consumed. Production UI is unchanged.
            call.startUnavailable = { nil }
            call.selectedVoice = { catalog.defaults.voice }
            call.makeBridge = { translation }
            let preparingAt = ProcessInfo.processInfo.systemUptime
            call.onChange = {
                // Observation only. No callback may start or repeat a call.
                if let failure = call.lastFailureCode { result["error"] = CarrierEvaluationAuthorization.safeCode(failure) }
            }
            watchdog = Task { @MainActor in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                    let now = ProcessInfo.processInfo.systemUptime
                    if now >= authorization.stopDeadline(started: preparingAt, connectedAt: connectedAt) {
                        deadlineReached = connectedAt == nil
                        localStopRequested = connectedAt != nil
                        call.endCall(); return
                    }
                    if !call.active || call.phaseKey == .callsEnding || call.phaseKey == .callsFailed { return }
                }
            }
            // Exactly one start site. CallModel prepares both real translation
            // directions before opening its carrier socket and sending start.
            result["startRequests"] = 1
            call.startCall()
            guard call.active else { throw RuntimeFailure(code: "CARRIER_START_REJECTED") }
            while call.active && call.phaseKey != .callsConnected {
                if call.phaseKey == .callsEnding || call.phaseKey == .callsFailed { break }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard call.phaseKey == .callsConnected else {
                throw RuntimeFailure(code: deadlineReached ? "CARRIER_SETUP_DEADLINE" : (call.lastFailureCode ?? "CARRIER_NOT_CONNECTED"))
            }
            connectedAt = ProcessInfo.processInfo.systemUptime
            decodedAtAnswer = decoded.map { $0.snapshot() }
            result["answerConfirmed"] = true
            result["connectedAfterSeconds"] = connectedAt! - began
            result["dualReadyBeforeDial"] = true
            guard audio.started else { throw RuntimeFailure(code: "SYNTHETIC_INPUT_NOT_READY") }
            var frame = 0, nextFrame = ProcessInfo.processInfo.systemUptime
            while call.active && call.phaseKey == .callsConnected && !localStopRequested {
                let remaining = nextFrame - ProcessInfo.processInfo.systemUptime
                if remaining > 0 { try await Task.sleep(for: .seconds(remaining)) }
                guard call.active, call.phaseKey == .callsConnected, !localStopRequested else { break }
                let openingOffset = frame * 480
                let isClosing = openingOffset >= closingOffset
                let clip = isClosing ? closingFixture : fixture
                let offset = isClosing ? openingOffset - closingOffset : openingOffset
                var samples = Array(repeating: Float(0), count: 480)
                if offset < clip.count {
                    let count = min(480, clip.count - offset)
                    samples.replaceSubrange(0..<count, with: clip[offset..<(offset + count)])
                }
                audio.emit(samples)
                submitted += samples.count; frame += 1
                fixtureFinished = frame * 480 >= fixture.count
                closingFixtureFinished = frame * 480 >= closingOffset + closingFixture.count
                // Do not burst-catch-up after a suspended simulator.
                nextFrame = max(nextFrame + 0.02, ProcessInfo.processInfo.systemUptime)
            }
            if let failure = call.lastFailureCode { throw RuntimeFailure(code: failure) }
        } catch {
            result["error"] = LiveStartEvidence.safeFailureCode(error)
        }

        watchdog?.cancel()
        // One production cleanup owner. beginSignOut captures the current End
        // attempt; it does not remove account or gateway credentials.
        bridge?.muteNow()
        let fenced = incoming.snapshot()
        audio.emit(Array(repeating: 0.25, count: 480))
        var cleanupConfirmed = false
        if let model {
            do { try await model.beginSignOut().value; cleanupConfirmed = true }
            catch { result["cleanupError"] = LiveStartEvidence.safeFailureCode(error) }
            if let failure = model.lastFailureCode { result["error"] = CarrierEvaluationAuthorization.safeCode(failure) }
            model.onChange = nil
        } else if let bridge {
            let closeError = await bridge.stop()
            cleanupConfirmed = closeError == nil
            if let closeError { result["cleanupError"] = CarrierEvaluationAuthorization.safeCode(closeError) }
        }
        // The model has awaited transport.stop. A second read returns its cached
        // terminal result and cannot open a socket, send start or dial again.
        let carrierClosed = await transport?.stop() ?? false
        let directions = bridge?.diagnosticSnapshot ?? [:]
        let providerClosed = directions.count == 2 && directions.values.allSatisfy {
            $0["providerClosed"] == .bool(true) && $0["captureComplete"] == .bool(true)
                && $0["inputDrained"] == .bool(true) && $0["wireIncomplete"] == .bool(false)
                && $0["hasOpenTurns"] == .bool(false)
        }
        await authRuntime?.shutdown()
        try? await Task.sleep(for: .milliseconds(200))
        let final = incoming.snapshot()
        let decodedFinal = decoded.map { $0.snapshot() }
        let decodedSpeech = zip(decodedFinal, decodedAtAnswer).map { current, baseline in current.nonzero - baseline.nonzero }
        let fenceHeld = fenced.frames == final.frames
        result["connected"] = connectedAt != nil
        result["fixtureFinished"] = fixtureFinished
        result["closingFixtureFinished"] = closingFixtureFinished
        result["hangupRequestedByCaptionVox"] = localStopRequested
        result["submittedSamples"] = submitted
        result["gatewayCreations"] = gatewayCreations
        result["carrierClosureConfirmed"] = carrierClosed
        result["providerClosureConfirmed"] = providerClosed
        result["cleanupConfirmed"] = cleanupConfirmed
        result["modelInactive"] = model?.active == false
        result["outputAfterStop"] = !fenceHeld
        result["incomingMixedAudio"] = final.statistics
        result["outgoingTranslatedNonzeroSamples"] = decodedSpeech[0]
        result["incomingTranslatedNonzeroSamples"] = decodedSpeech[1]
        result["seconds"] = ProcessInfo.processInfo.systemUptime - began
        result["directions"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(directions))
        if result["error"] == nil && result["cleanupError"] == nil {
            if connectedAt != nil && fixtureFinished && closingFixtureFinished && localStopRequested
                && final.nonzero > 0 && decodedSpeech.allSatisfy({ $0 > 0 }) && carrierClosed && providerClosed
                && cleanupConfirmed && fenceHeld && !incoming.overflowed && decoded.allSatisfy({ !$0.overflowed }) && gatewayCreations == 1 {
                result["status"] = "CARRIER_AND_TRANSLATED_RETURN_AUDIO_CLOSED"
            } else { result["error"] = "CARRIER_EVALUATION_INCOMPLETE" }
        }
        // Recipient-derived audio stays private and is never an attachment.
        try Data(decodedFinal[1].pcm.dropFirst(decodedAtAnswer[1].pcm.count))
            .write(to: output.appendingPathComponent("incoming-en.pcm"), options: .atomic)
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("results.json"), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        attachment.name = "Single-carrier-evaluation"; attachment.lifetime = .keepAlways; add(attachment)
        XCTAssertNil(result["error"], "Carrier evaluation failed; see sanitized result metadata.")
        XCTAssertTrue(carrierClosed, "Carrier closure remains unconfirmed; do not retry.")
        XCTAssertTrue(providerClosed && cleanupConfirmed, "Provider cleanup remains unconfirmed.")
        XCTAssertTrue(fenceHeld, "Translated output escaped the Stop fence.")
        #endif
    }

    func testAuthorizationCannotBeReusedAfterConsumptionOrRestaging() throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        let data = try validAuthorization()
        try data.write(to: folder.appendingPathComponent("run.json"))
        _ = try CarrierEvaluationAuthorization.consume(in: folder)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("run.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("consumed.json").path))
        try data.write(to: folder.appendingPathComponent("run.json"))
        XCTAssertThrowsError(try CarrierEvaluationAuthorization.consume(in: folder))
    }

    func testAuthorizationCrashClaimPermanentlyPreventsDial() throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        try validAuthorization().write(to: folder.appendingPathComponent("run.json"))
        // Represents a crash after exclusive creation but before the rename.
        try Data().write(to: folder.appendingPathComponent("authorization.claim"))
        XCTAssertThrowsError(try CarrierEvaluationAuthorization.consume(in: folder))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("run.json").path))
    }

    func testConcurrentAuthorizationClaimsHaveExactlyOneWinner() async throws {
        let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
        try validAuthorization().write(to: folder.appendingPathComponent("run.json"))
        let winners = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<12 {
                group.addTask { (try? CarrierEvaluationAuthorization.consume(in: folder)) != nil }
            }
            var count = 0
            for await claimed in group { if claimed { count += 1 } }
            return count
        }
        XCTAssertEqual(winners, 1)
        XCTAssertThrowsError(try CarrierEvaluationAuthorization.consume(in: folder))
    }

    func testInvalidAuthorizationDoesNotCreateAClaim() throws {
        let changes: [[String: Any]] = [["authorization": "NO"], ["authorizationMarker": "missing"],
            ["maxDurationSeconds": 121], ["maxDurationSeconds": 119], ["maxDurationSeconds": 45],
            ["maxBudgetUSD": 1.01], ["maxBudgetUSD": 0.01], ["connectedObservationSeconds": 121],
            ["gatewayLimitsVerified": false], ["number": "invalid"], ["fixture": "../other.wav"],
            ["closingFixture": "../other.wav"], ["closingFixture": "caller.wav"],
            ["expiresAt": "2000-01-01T00:00:00Z"]]
        for change in changes {
            let folder = try temporaryFolder(); defer { try? FileManager.default.removeItem(at: folder) }
            try validAuthorization(changing: change).write(to: folder.appendingPathComponent("run.json"))
            XCTAssertThrowsError(try CarrierEvaluationAuthorization.consume(in: folder))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("authorization.claim").path))
        }
    }

    func testDelayedAnswerCannotResetCarrierDeadlineOrConsumeHangupReserve() throws {
        let authorization = try JSONDecoder().decode(CarrierEvaluationAuthorization.self,
            from: validAuthorization(changing: ["connectedObservationSeconds": 60]))
        XCTAssertEqual(authorization.stopDeadline(started: 100, connectedAt: nil), 160)
        XCTAssertEqual(authorization.stopDeadline(started: 100, connectedAt: 110), 170)
        // A late answer cannot extend 120 seconds by another observation window.
        XCTAssertEqual(authorization.stopDeadline(started: 100, connectedAt: 159), 208)
        XCTAssertEqual(authorization.stopDeadline(started: 100, connectedAt: 159) + 12, 220)
    }

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func validAuthorization(changing changes: [String: Any] = [:]) throws -> Data {
        // Reserved fictional number, used only for local filesystem tests.
        var object: [String: Any] = ["number": "+12025550123", "authorization": "ONE_PSTN_CALL_APPROVED",
            "authorizationMarker": UUID().uuidString, "maxDurationSeconds": 120, "maxBudgetUSD": 1,
            "connectedObservationSeconds": 45, "gatewayLimitsVerified": true, "fixture": "caller.wav", "closingFixture": "closing.wav",
            "expiresAt": ISO8601DateFormatter().string(from: Date().addingTimeInterval(600))]
        for (key, value) in changes { object[key] = value }
        return try JSONSerialization.data(withJSONObject: object)
    }
    private func readFixture(_ name: String, in folder: URL) throws -> [Float] {
        let url = folder.appendingPathComponent(name)
        guard url.resolvingSymlinksInPath().deletingLastPathComponent() == folder.resolvingSymlinksInPath() else {
            throw RuntimeFailure(code: "INVALID_CARRIER_FIXTURE")
        }
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate == 24_000, file.processingFormat.channelCount == 1,
              file.length > 0, file.length <= 15 * 24_000,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw RuntimeFailure(code: "INVALID_CARRIER_FIXTURE")
        }
        try file.read(into: buffer)
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { throw RuntimeFailure(code: "EMPTY_CARRIER_FIXTURE") }
        let samples = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        guard samples.allSatisfy({ $0.isFinite && abs($0) <= 1 }) else { throw RuntimeFailure(code: "INVALID_CARRIER_FIXTURE") }
        return samples
    }
}

private struct CarrierEvaluationAuthorization: Decodable, Sendable {
    let number: String, authorization: String, authorizationMarker: String, fixture: String, closingFixture: String, expiresAt: String
    let maxDurationSeconds: Int, connectedObservationSeconds: Int
    let maxBudgetUSD: Double
    let gatewayLimitsVerified: Bool

    // The transport waits at most ten seconds for confirmed hangup. Reserve
    // twelve within the original authorization, including preparation/ringing.
    func stopDeadline(started: Double, connectedAt: Double?) -> Double {
        min(started + Double(maxDurationSeconds) - 12,
            connectedAt.map { $0 + Double(connectedObservationSeconds) } ?? (started + 60))
    }

    static func consume(in folder: URL) throws -> Self {
        let source = folder.appendingPathComponent("run.json")
        let consumed = folder.appendingPathComponent("consumed.json")
        let claim = folder.appendingPathComponent("authorization.claim")
        let attributes = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard !FileManager.default.fileExists(atPath: consumed.path), attributes.isRegularFile == true,
              attributes.isSymbolicLink != true else { throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_REJECTED") }
        let bytes = try Data(contentsOf: source)
        guard bytes.count <= 16_384 else { throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_REJECTED") }
        let value = try JSONDecoder().decode(Self.self, from: bytes)
        let now = Date()
        guard value.authorization == "ONE_PSTN_CALL_APPROVED", UUID(uuidString: value.authorizationMarker) != nil,
              CallPhoneNumber.normalized(value.number) == value.number,
              value.maxDurationSeconds == 120, value.maxBudgetUSD == 1,
              (15...60).contains(value.connectedObservationSeconds),
              value.connectedObservationSeconds <= value.maxDurationSeconds - 12, value.gatewayLimitsVerified,
              value.fixture == (value.fixture as NSString).lastPathComponent, value.fixture.hasSuffix(".wav"),
              value.closingFixture != value.fixture, value.closingFixture == (value.closingFixture as NSString).lastPathComponent,
              value.closingFixture.hasSuffix(".wav"),
              let expiry = ISO8601DateFormatter().date(from: value.expiresAt), expiry > now,
              expiry.timeIntervalSince(now) <= 900 else { throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_REJECTED") }
        // O_EXCL is the linearization point across processes. Preserve the claim
        // on every subsequent error; ambiguity must never become another call.
        let descriptor = Darwin.open(claim.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_ALREADY_CLAIMED") }
        defer { Darwin.close(descriptor) }
        guard fsync(descriptor) == 0, Darwin.rename(source.path, consumed.path) == 0 else {
            throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_CLAIM_FAILED")
        }
        let directory = Darwin.open(folder.path, O_RDONLY)
        guard directory >= 0 else { throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_CLAIM_FAILED") }
        defer { Darwin.close(directory) }
        guard fsync(directory) == 0 else { throw RuntimeFailure(code: "CARRIER_AUTHORIZATION_CLAIM_FAILED") }
        return value
    }
    static func safeCode(_ code: String) -> String {
        code.range(of: "^[A-Z][A-Z0-9_]{0,79}$", options: .regularExpression) != nil ? code : "CARRIER_EVALUATION_FAILED"
    }
}

private final class CarrierEvaluationPCM: @unchecked Sendable {
    struct Snapshot {
        let pcm: Data, frames: Int, nonzero: Int
        var statistics: [String: Int] { ["frames": frames, "samples": pcm.count / 2, "nonzeroSamples": nonzero] }
    }
    private let lock = NSLock()
    private var pcm = Data(), frames = 0, nonzero = 0, overflow = false
    var overflowed: Bool { lock.withLock { overflow } }
    func append(_ data: Data) -> Bool {
        lock.withLock {
            guard data.count.isMultiple(of: 2), pcm.count + data.count <= 7_200_000 else { overflow = true; return false }
            pcm.append(data); frames += 1
            for offset in stride(from: 0, to: data.count, by: 2) {
                if data[offset] != 0 || data[offset + 1] != 0 { nonzero += 1 }
            }
            return true
        }
    }
    func snapshot() -> Snapshot { lock.withLock { Snapshot(pcm: pcm, frames: frames, nonzero: nonzero) } }
}

@MainActor
private final class CarrierEvaluationAudio: CallAudioIO {
    private nonisolated let output: CarrierEvaluationPCM
    private var microphone: (@Sendable ([Float]) -> Void)?
    private(set) var started = false
    init(output: CarrierEvaluationPCM) { self.output = output }
    func prepare() async throws {}
    func start(microphone: @escaping @Sendable ([Float]) -> Void, failure: @escaping @Sendable (String) -> Void) throws {
        self.microphone = microphone; started = true
    }
    nonisolated func play(_ pcm16LE24k: Data) -> Bool { output.append(pcm16LE24k) }
    func emit(_ samples: [Float]) { microphone?(samples) }
    func setMuted(_ value: Bool) {}
    func muteNow() {}
    func stop() throws {}
}

@MainActor
private final class CarrierEvaluationNoLoginBrowser: MobileAuthBrowser {
    func open(_ url: URL, completion: @escaping @MainActor (MobileAuthBrowserOutcome) -> Void) -> Bool { false }
    func close() {}
}
