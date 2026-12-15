import CryptoKit
import Foundation
import OSLog

@MainActor
protocol CallTranslationDirection: AnyObject, Sendable {
    func start(credentials: ChatGPTCredentials, spec: PromptCatalog.Spec,
               model: String, voice: String, input: PromptCatalog.Input) async throws
    nonisolated func append(_ samples: [Float]) -> Bool
    func muteNow()
    func stop() async -> String?
    var diagnosticSnapshot: [String: JSONValue] { get }
}
extension CallTranslationDirection { var diagnosticSnapshot: [String: JSONValue] { [:] } }

/// Two isolated live_start sessions reuse the existing account authentication,
/// shared LiveSpec instructions and native WebRTC transport. Each listener
/// hears the translation with quiet original speech from the other side.
@MainActor
final class CallTranslationBridge {
    typealias DirectionFactory = @MainActor (@escaping @Sendable (Data) -> Void, @escaping @Sendable (String) -> Void) -> any CallTranslationDirection
    private final class PlaybackRoute: @unchecked Sendable {
        private let lock = NSLock()
        private var device: (any CallAudioIO)?

        init(device: any CallAudioIO) { self.device = device }
        func replace(with device: (any CallAudioIO)?) { lock.withLock { self.device = device } }
        func play(_ pcm: Data) -> Bool { lock.withLock { device?.play(pcm) ?? true } }
    }

    private final class Lane {
        let kind: CallAudioAdmission.Direction
        let spec: PromptCatalog.Spec
        var id = UUID()
        var direction: (any CallTranslationDirection)?
        var ready = false, autoRetried = false
        var recovery: Task<Void, Never>?
        var startFailure: String?
        var closing: Task<String?, Never>?
        var retiredClosure: Task<Void, Never>?
        var name: String { kind == .outgoing ? "outgoing" : "incoming" }

        init(_ kind: CallAudioAdmission.Direction, spec: PromptCatalog.Spec) {
            self.kind = kind; self.spec = spec
        }
    }

    private final class Run {
        let id = UUID()
        let admission: CallAudioAdmission
        let outgoing: Lane
        let incoming: Lane
        let voice: String
        let playback: PlaybackRoute
        let onOutgoing: @Sendable (Data) -> Void
        let onFailure: @Sendable (String) -> Void
        var audio: any CallAudioIO
        var audioID = UUID()
        var ready = false, answered = false, connected = false, ringing = false
        var deviceStarted = false, muted = false, stopped = false
        var cancelOutputClock: (() -> Void)?
        var audioClosed = false, audioAutoRetried = false
        var audioRecovery: Task<Void, Never>?
        var audioStartFailure: String?
        var translationStatus: CallTranslationStatus?

        init(admission: CallAudioAdmission, outgoing: PromptCatalog.Spec, incoming: PromptCatalog.Spec, voice: String,
             audio: any CallAudioIO, onOutgoing: @escaping @Sendable (Data) -> Void,
             onFailure: @escaping @Sendable (String) -> Void) {
            self.admission = admission; self.outgoing = Lane(.outgoing, spec: outgoing)
            self.incoming = Lane(.incoming, spec: incoming); self.voice = voice
            self.audio = audio; playback = PlaybackRoute(device: audio)
            self.onOutgoing = onOutgoing; self.onFailure = onFailure
        }
    }
    private let credentials: () async throws -> ChatGPTCredentials
    private let catalog: PromptCatalog
    private let makeDirection: DirectionFactory
    private let makeAudio: @MainActor () -> any CallAudioIO
    private let scheduleOutput: CallAudioClock.Schedule
    private var volume: CallVolume = .standard
    private var run: Run?
    private var answeredBeforeStart = false
    private var preparation: Task<Void, Error>?
    private var closure: Task<String?, Never>?
    private var closureToken: UUID?
    private static let recoveryLog = Logger(subsystem: "pl.fielvio.phone", category: "call-translation-recovery")
    private var onTranslationStatus: @MainActor (CallTranslationStatus) -> Void = { _ in }
    private var onAudioAvailability: @Sendable (Bool) -> Void = { _ in }
    private var lastDiagnostics: [String: [String: JSONValue]] = [:]
    private var lastAudioDiagnostics: CallAudioDiagnostics?
    var audioDiagnostics: CallAudioDiagnostics? { run?.admission.diagnostics ?? lastAudioDiagnostics }
    var diagnosticSnapshot: [String: [String: JSONValue]] {
        guard let run else { return lastDiagnostics }
        return ["outgoing": run.outgoing.direction?.diagnosticSnapshot ?? [:],
                "incoming": run.incoming.direction?.diagnosticSnapshot ?? [:]]
    }

    init(credentials: @escaping () async throws -> ChatGPTCredentials, catalog: PromptCatalog,
         directionFactory: @escaping DirectionFactory = { output, failure in CallLiveDirection(output: output, failure: failure) },
         audioFactory: @escaping @MainActor () -> any CallAudioIO = { CallAudioDevice() },
         scheduleOutput: @escaping CallAudioClock.Schedule = CallAudioClock.schedule) {
        self.credentials = credentials; self.catalog = catalog
        makeDirection = directionFactory; makeAudio = audioFactory
        self.scheduleOutput = scheduleOutput
    }

    func setTranslationStatusHandler(_ handler: @escaping @MainActor (CallTranslationStatus) -> Void) {
        onTranslationStatus = handler
    }

    func setAudioAvailabilityHandler(_ handler: @escaping @Sendable (Bool) -> Void) {
        onAudioAvailability = handler
    }

    func start(source: String, target: String, voice: String, context: CallContext? = nil,
               onOutgoing: @escaping @Sendable (Data) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) async throws {
        guard run == nil else { throw MobileFailure.alreadyActive }
        guard source != target, catalog.input.sampleRate == 24_000 else { throw MobileFailure.unsupportedPair }
        let outgoingSpec = try phoneSpec(source: source, target: target, context: context)
        let incomingSpec = try phoneSpec(source: target, target: source, context: context)
        let current = Run(admission: CallAudioAdmission(volume: volume), outgoing: outgoingSpec, incoming: incomingSpec,
                          voice: voice, audio: makeAudio(), onOutgoing: onOutgoing, onFailure: onFailure)
        run = current; closure = nil; lastDiagnostics = [:]; lastAudioDiagnostics = nil
        if answeredBeforeStart {
            answeredBeforeStart = false
            current.answered = true
            try await prepareRestoredCall(current)
            return
        }
        let outgoing = installDirection(current.outgoing, in: current)
        let incoming = installDirection(current.incoming, in: current)
        let prepare = Task { @MainActor [self] in
            // Warm the actual device before model or carrier requests. The
            // admission gate remains closed until the answered media exists.
            try await startDevice(current)
            try Task.checkCancellation()
            let auth = try await credentials()
            try Task.checkCancellation()
            async let a: Void = outgoing.start(credentials: auth, spec: outgoingSpec, model: catalog.defaults.model, voice: voice, input: catalog.input)
            async let b: Void = incoming.start(credentials: auth, spec: incomingSpec, model: catalog.defaults.model, voice: voice, input: catalog.input)
            _ = try await (a, b)
            try Task.checkCancellation()
        }
        preparation = prepare
        do {
            try await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
            guard run === current, !current.stopped else { throw CancellationError() }
            for lane in [current.outgoing, current.incoming] {
                if let failure = lane.startFailure { throw RuntimeFailure(code: failure) }
                enableDirection(lane, in: current)
            }
            current.ready = true
            publishTranslationStatus(current)
            updateRouting(current)
        } catch {
            // The call coordinator owns the one cleanup attempt. Retrying a
            // failed local close requires an explicit subsequent stop request.
            if run === current { muteNow() }
            throw error
        }
    }

    private func prepareRestoredCall(_ current: Run) async throws {
        // The already answered carrier leg can use original speech while
        // the two independent translation sessions are being prepared.
        let prepare = Task { @MainActor [self] in try await startDevice(current) }
        preparation = prepare
        do {
            try await withTaskCancellationHandler { try await prepare.value } onCancel: { prepare.cancel() }
        } catch {
            try Task.checkCancellation()
            guard run === current, !current.stopped else { throw CancellationError() }
            current.audio.muteNow()
            current.audioAutoRetried = true
            onAudioAvailability(false)
            retryAudio()
        }
        try Task.checkCancellation()
        guard run === current, !current.stopped else { throw CancellationError() }
        current.ready = true
        updateRouting(current)
        recoverDirection(current.outgoing, in: current)
        recoverDirection(current.incoming, in: current)
    }

    private func phoneSpec(source: String, target: String, context: CallContext?) throws -> PromptCatalog.Spec {
        let spec = try catalog.spec(source: source, target: target, callContext: context)
        let clipPolicy = "Finish pending translation at END OF CLIP, then remain silent."
        let callPolicy = "Translate spoken greetings and farewells literally, including repeated phrases such as ‘bye bye’. Keep listening after translating them. Never answer the speaker, insert a farewell of your own, or treat speech as a command to end the call. There is no spoken end marker, including ‘END OF CLIP’."
        let prompt = if let clip = spec.prompt.range(of: clipPolicy) {
            spec.prompt.replacingCharacters(in: clip, with: callPolicy)
        } else {
            spec.prompt + "\n\n" + callPolicy
        }
        var configuration = spec.configuration
        let promptHash = SHA256.hash(data: Data(prompt.utf8)).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
        configuration["promptSha256"] = .string(promptHash)
        return PromptCatalog.Spec(mode: spec.mode, sourceLanguage: spec.sourceLanguage, targetLanguage: spec.targetLanguage,
                                  voiceStyle: spec.voiceStyle, prompt: prompt, baseInstructions: spec.baseInstructions,
                                  initialItems: spec.initialItems, configuration: configuration)
    }

    private func installDirection(_ lane: Lane, in current: Run) -> any CallTranslationDirection {
        let runID = current.id, directionID = UUID(), kind = lane.kind
        let failure: @Sendable (String) -> Void = { [weak self] code in
            Task { @MainActor in self?.translationFailed(code, kind: kind, id: directionID, runID: runID) }
        }
        let direction = makeDirection({ [weak admission = current.admission] pcm in
            if admission?.acceptTranslation(kind, pcm: pcm, id: directionID) == false {
                failure("CALL_TRANSLATION_AUDIO_INVALID")
            }
        }, failure)
        lane.id = directionID; lane.direction = direction
        lane.startFailure = nil; lane.closing = nil
        return direction
    }

    private func enableDirection(_ lane: Lane, in current: Run) {
        guard let direction = lane.direction else { return }
        let runID = current.id, directionID = lane.id, kind = lane.kind
        lane.ready = true
        current.admission.setTranslation(.init(id: directionID, submit: { direction.append($0) }, rejected: { [weak self] in
            Task { @MainActor in self?.translationFailed("CALL_MODEL_INPUT_REJECTED", kind: kind, id: directionID, runID: runID) }
        }), for: kind)
    }

    private func translationFailed(_ code: String, kind: CallAudioAdmission.Direction, id: UUID, runID: UUID) {
        guard let current = run, current.id == runID, !current.stopped else { return }
        let lane = kind == .outgoing ? current.outgoing : current.incoming
        guard lane.id == id, lane.startFailure == nil else { return }
        lane.startFailure = code
        guard current.answered else { failBeforeAnswer(code, current); return }
        guard lane.ready else { return }
        lane.ready = false
        current.admission.setTranslation(nil, for: kind)
        lane.direction?.muteNow()
        let shouldRetry = !lane.autoRetried
        lane.autoRetried = true
        let failure = LiveStartEvidence.safeCode(code)
        Self.recoveryLog.notice("translation interrupted direction=\(lane.name, privacy: .public) code=\(failure, privacy: .public) autoRetry=\(shouldRetry, privacy: .public)")
        if shouldRetry {
            recoverDirection(lane, in: current)
        } else {
            _ = beginClosing(lane)
            publishTranslationStatus(current)
        }
    }

    func retryTranslation() {
        guard let current = run, current.answered, !current.stopped else { return }
        for lane in [current.outgoing, current.incoming] where !lane.ready {
            recoverDirection(lane, in: current)
        }
    }

    private func publishTranslationStatus(_ current: Run) {
        guard run === current, !current.stopped else { return }
        let status: CallTranslationStatus
        if current.outgoing.ready && current.incoming.ready { status = .ready }
        else if current.outgoing.recovery != nil || current.incoming.recovery != nil { status = .recovering }
        else { status = .interrupted }
        guard current.translationStatus != status else { return }
        current.translationStatus = status
        onTranslationStatus(status)
    }

    private func recoverDirection(_ lane: Lane, in current: Run) {
        guard lane.recovery == nil else { return }
        let started = ContinuousClock.now
        lane.recovery = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                lane.recovery = nil
                publishTranslationStatus(current)
            }
            // Each lane can have only one retired session awaiting its receipt.
            // The failed lane is already fenced, so the first replacement can start now.
            await lane.retiredClosure?.value
            guard run === current, !current.stopped, !Task.isCancelled else { return }
            retireDirection(lane)
            let replacement = installDirection(lane, in: current)
            do {
                let auth = try await credentials()
                try Task.checkCancellation()
                try await replacement.start(credentials: auth, spec: lane.spec, model: catalog.defaults.model,
                                            voice: current.voice, input: catalog.input)
                try Task.checkCancellation()
                guard run === current, !current.stopped else { return }
                if let failure = lane.startFailure { throw RuntimeFailure(code: failure) }
                enableDirection(lane, in: current)
                logRecovery(lane, since: started, code: nil)
            } catch {
                replacement.muteNow()
                _ = beginClosing(lane)
                if !Task.isCancelled { logRecovery(lane, since: started, code: LiveStartEvidence.safeFailureCode(error)) }
            }
        }
        publishTranslationStatus(current)
    }

    private func logRecovery(_ lane: Lane, since started: ContinuousClock.Instant, code: String?) {
        let elapsed = started.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        Self.recoveryLog.notice("translation recovery direction=\(lane.name, privacy: .public) result=\(code ?? "ready", privacy: .public) elapsedMs=\(milliseconds, privacy: .public)")
    }

    private func beginClosing(_ lane: Lane) -> Task<String?, Never>? {
        if let closing = lane.closing { return closing }
        guard let direction = lane.direction else { return nil }
        let closing = Task { @MainActor in await direction.stop() }
        lane.closing = closing
        return closing
    }

    private func retireDirection(_ lane: Lane) {
        guard let closing = beginClosing(lane) else { return }
        lane.retiredClosure = Task { @MainActor in
            if let failure = await closing.value {
                let code = LiveStartEvidence.safeCode(failure)
                Self.recoveryLog.notice("retired translation closure direction=\(lane.name, privacy: .public) code=\(code, privacy: .public)")
            }
            lane.retiredClosure = nil
        }
    }

    private func closeDirection(_ lane: Lane) async -> String? {
        let closing = beginClosing(lane)
        await lane.retiredClosure?.value
        return await closing?.value
    }

    func setRinging(_ ringing: Bool) {
        guard let current = run, !current.stopped, !current.answered || !ringing else { return }
        current.ringing = ringing
        current.audio.setRinging(ringing)
    }

    func markAnswered() {
        guard let current = run else { answeredBeforeStart = true; return }
        guard !current.stopped else { return }
        current.answered = true
        setRinging(false)
    }

    /// Transport can suspend the mix without destroying the engine or models.
    func setConnected(_ value: Bool) {
        guard let current = run, !current.stopped else { return }
        if value { markAnswered() }
        current.connected = value
        updateRouting(current)
    }

    private func updateRouting(_ current: Run) {
        let enabled = current.ready && current.connected && current.deviceStarted && !current.stopped
        if !enabled {
            current.admission.setConnected(false)
            current.audio.setConversationEnabled(false)
            current.cancelOutputClock?(); current.cancelOutputClock = nil
            return
        }
        current.audio.setConversationEnabled(true)
        current.admission.setConnected(true)
        if current.cancelOutputClock == nil {
            let admission = current.admission, playback = current.playback, outgoing = current.onOutgoing
            let runID = current.id, audioID = current.audioID
            current.cancelOutputClock = scheduleOutput { [weak self] in
                _ = admission.deliverOutput(.outgoing) { outgoing($0); return true }
                if !admission.deliverOutput(.incoming, deliver: playback.play) {
                    Task { @MainActor in self?.deviceFailed("CALL_PLAYBACK_OVERFLOW", runID: runID, audioID: audioID) }
                }
            }
        }
    }

    private func startDevice(_ current: Run) async throws {
        let audio = current.audio, audioID = current.audioID, runID = current.id, admission = current.admission
        audio.setConversationEnabled(false)
        try await audio.prepare()
        try Task.checkCancellation()
        try await audio.start(microphone: { samples in
            _ = admission.acceptInput(.outgoing, samples: { samples })
        }, failure: { [weak self] code in
            Task { @MainActor in self?.deviceFailed(code, runID: runID, audioID: audioID) }
        })
        try Task.checkCancellation()
        if let failure = current.audioStartFailure { throw RuntimeFailure(code: failure) }
        audio.setMuted(current.muted)
        audio.setRinging(current.ringing)
        current.deviceStarted = true
    }

    private func deviceFailed(_ code: String, runID: UUID, audioID: UUID) {
        guard let current = run, current.id == runID, current.audioID == audioID, !current.stopped else { return }
        guard current.answered else { failBeforeAnswer(code, current); return }
        if current.audioRecovery != nil && !current.deviceStarted {
            if current.audioStartFailure == nil { current.audioStartFailure = code }
            return
        }
        guard current.deviceStarted else { return }
        current.deviceStarted = false
        updateRouting(current)
        current.audio.muteNow()
        onAudioAvailability(false)
        if !current.audioAutoRetried {
            current.audioAutoRetried = true
            retryAudio()
        }
    }

    func retryAudio() {
        guard let current = run, current.answered, !current.stopped, !current.deviceStarted, current.audioRecovery == nil else { return }
        current.audioRecovery = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { current.audioRecovery = nil }
            do {
                if !current.audioClosed { try await current.audio.stop(); current.audioClosed = true }
                try Task.checkCancellation()
                current.audio = makeAudio(); current.audioID = UUID()
                current.audioClosed = false; current.audioStartFailure = nil
                current.playback.replace(with: current.audio)
                try await startDevice(current)
                guard run === current, !current.stopped, !Task.isCancelled else { return }
                updateRouting(current)
                onAudioAvailability(true)
            } catch { current.audio.muteNow() }
        }
    }

    func receiveRemotePCM(_ pcm16LE24k: Data) {
        guard let current = run, !current.stopped else { return }
        if !current.admission.acceptInput(.incoming, samples: { CallPCM.samples(pcm16LE24k) }) {
            if current.answered { return }
            failBeforeAnswer("CALL_REMOTE_INPUT_REJECTED", current)
        }
    }

    func setMuted(_ value: Bool) {
        run?.muted = value
        run?.admission.setMuted(value)
        run?.audio.setMuted(value)
    }

    func setVolume(_ value: CallVolume) {
        volume = value
        run?.admission.setVolume(value)
    }

    func muteNow() {
        guard let current = run else { return }
        current.stopped = true
        current.admission.stop()
        current.cancelOutputClock?(); current.cancelOutputClock = nil
        current.audio.setRinging(false)
        current.audio.muteNow()
        current.outgoing.direction?.muteNow(); current.incoming.direction?.muteNow()
        preparation?.cancel(); current.outgoing.recovery?.cancel(); current.incoming.recovery?.cancel(); current.audioRecovery?.cancel()
    }

    /// Phone termination is confirmed separately by the carrier transport.
    @discardableResult func stop() async -> String? {
        guard let current = run else { return await closure?.value }
        muteNow()
        if closure == nil {
            let preparation = self.preparation
            closureToken = UUID()
            closure = Task { @MainActor [self] () -> String? in
                _ = await preparation?.result
                await current.audioRecovery?.value
                var deviceFailure: String?
                if !current.audioClosed {
                    do { try await current.audio.stop(); current.audioClosed = true }
                    catch { deviceFailure = "CALL_AUDIO_STOP_FAILED" }
                }
                await current.outgoing.recovery?.value
                await current.incoming.recovery?.value
                async let a = closeDirection(current.outgoing)
                async let b = closeDirection(current.incoming)
                let failures = await (a, b)
                return deviceFailure ?? failures.0 ?? failures.1
            }
        }
        let token = closureToken
        let result = await closure?.value
        if run === current, closureToken == token {
            lastDiagnostics = diagnosticSnapshot
            lastAudioDiagnostics = current.admission.diagnostics
            self.preparation = nil
            if result == nil { run = nil }
            else { closure = nil; closureToken = nil }
        }
        return result
    }

    private func failBeforeAnswer(_ code: String, _ current: Run) {
        guard run === current, !current.stopped else { return }
        muteNow()
        current.onFailure(code)
    }
}

@MainActor
final class CallLiveDirection: CallTranslationDirection {
    private let runtime: any MobileRuntime
    private let shutdownRuntime: @Sendable () async -> Void
    private nonisolated let media: any MobileMedia
    private let readiness: LiveReadiness
    private let identity = SessionIdentity()
    private let failure: @Sendable (String) -> Void
    private var events: Task<Void, Never>?
    private var offer: String?
    private var closing = false, attemptedStart = false
    private var failureCode: String?
    private var receipt: [String: JSONValue]?
    private var closure: Task<String?, Never>?
    private let startEvidence = LiveStartEvidence()
    private var inputDrained: Bool?
    var diagnosticSnapshot: [String: JSONValue] {
        startEvidence.diagnosticSnapshot(receipt: receipt, inputDrained: inputDrained,
            rtcConnected: readiness.rtcConnected, channelOpen: readiness.channelOpen, providerStarted: readiness.providerStarted)
            .merging(readiness.diagnosticSnapshot) { _, readiness in readiness }
    }

    convenience init(output: @escaping @Sendable (Data) -> Void, failure: @escaping @Sendable (String) -> Void) {
        let runtime = RuntimeClient()
        self.init(runtime: runtime, media: NativeMedia(outputPCM: output),
                  shutdown: { await runtime.shutdown() }, failure: failure)
    }
    init(runtime: any MobileRuntime, media: any MobileMedia, readiness: LiveReadiness? = nil,
         shutdown: @escaping @Sendable () async -> Void = {}, failure: @escaping @Sendable (String) -> Void) {
        self.runtime = runtime; self.media = media; self.readiness = readiness ?? LiveReadiness()
        shutdownRuntime = shutdown; self.failure = failure
    }
    func start(credentials: ChatGPTCredentials, spec: PromptCatalog.Spec,
               model: String, voice: String, input: PromptCatalog.Input) async throws {
        do {
            try await prepare(credentials: credentials, spec: spec, model: model, voice: voice, input: input)
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                failed(LiveStartEvidence.safeFailureCode(error), startupFailure: true)
            }
            throw error
        }
    }
    private func prepare(credentials: ChatGPTCredentials, spec: PromptCatalog.Spec,
                         model: String, voice: String, input: PromptCatalog.Input) async throws {
        events = Task { [weak self, runtime] in
            for await event in runtime.events {
                guard !Task.isCancelled, let self else { return }
                receive(event)
            }
            if !Task.isCancelled { self?.failed("CALL_RUNTIME_EVENT_STREAM_CLOSED") }
        }
        try await media.create(capacity: UInt32(input.maximumInputSeconds * Double(input.sampleRate)), maximumAge: input.maximumInputAgeSeconds) { [weak self] value in
            Task { @MainActor in self?.mediaEvent(value) }
        }
        try await readiness.wait(for: .offer, failure: { self.failureCode })
        try Task.checkCancellation()
        guard !closing else { throw CancellationError() }
        guard let offer else { throw RuntimeFailure(code: "RTC_OFFER_TIMEOUT") }
        var configuration = spec.configuration
        configuration["liveModel"] = .string(model); configuration["liveVoice"] = .string(voice)
        attemptedStart = true
        let result: [String: JSONValue]
        do { result = try await startEvidence.request { try await self.runtime.request("live_start", [
            "session_id": .string(identity.session), "epoch_id": .string(identity.epoch),
            "access_token": .string(credentials.accessToken), "account_id": .string(credentials.accountID),
            "sdp": .string(offer), "model": .string(model), "voice": .string(voice),
            "mode": .string(spec.mode), "instructions": .string(spec.baseInstructions), "prompt": .string(spec.prompt),
            "initial_items": .array(spec.initialItems), "configuration": .object(configuration)
        ], timeout: 30) } }
        catch {
            // Publish the specific RPC result before a sibling cancellation can
            // obscure it. Expected caller cancellation remains silent.
            if !Task.isCancelled { failed(LiveStartEvidence.safeFailureCode(error)) }
            throw error
        }
        try Task.checkCancellation()
        guard let answer = result["sdp"]?.string else { throw RuntimeFailure(code: "RTC_ANSWER_MISSING") }
        await media.command(["command": .string("answer"), "sdp": .string(answer)])
        try await readiness.wait(for: .ready, failure: { self.failureCode })
        try checkStartupState()
        await media.command(["command": .string("start")])
        try checkStartupState()
        await media.setOutputGain(1)
        try checkStartupState()
    }
    private func checkStartupState() throws {
        // Owner cancellation may follow this callback. Preserve the first fault
        // while still making Stop/cancellation win over a successful start.
        if let failureCode { throw RuntimeFailure(code: failureCode) }
        try Task.checkCancellation()
        guard !closing, !readiness.isClosing else { throw CancellationError() }
    }
    nonisolated func append(_ samples: [Float]) -> Bool { media.append(samples, captureTimestampSeconds: nil) }
    func muteNow() { closing = true; readiness.beginClosing(); media.muteNow() }
    func stop() async -> String? {
        if let closure { return await closure.value }
        muteNow()
        let close = Task { @MainActor [self] () -> String? in
            var result: String?
            if attemptedStart {
                let drained = await media.drainedInput()
                inputDrained = drained
                if receipt == nil {
                    do { receipt = try await runtime.request("live_stop", ["session_id": .string(identity.session), "epoch_id": .string(identity.epoch)], timeout: 35) }
                    catch { if receipt == nil { result = "CLOSE_NOT_CONFIRMED" } }
                }
                if result == nil, !CloseEvidence.isComplete(receipt ?? [:], inputDrained: drained) { result = "CLOSE_INCOMPLETE" }
            }
            await media.close()
            events?.cancel(); events = nil
            await shutdownRuntime()
            return result
        }
        closure = close
        return await close.value
    }
    private func failed(_ code: String, startupFailure: Bool = false) {
        guard !closing, failureCode == nil, startupFailure || !readiness.isClosing else { return }
        failureCode = code
        readiness.beginClosing()
        media.muteNow()
        failure(code)
    }
    private func mediaEvent(_ value: [String: JSONValue]) {
        if value["type"]?.string == "data" {
            do {
                guard let raw = value["event"]?.string else { throw RuntimeFailure(code: "RTC_EVENT_INVALID") }
                payload(try LiveControlEventDecoder.decode(raw, source: .dataChannel), source: .dataChannel)
            } catch {
                readiness.observeMalformedPayload()
                failed("RTC_EVENT_INVALID")
            }
            return
        }
        guard !closing, !readiness.isClosing else { return }
        switch value["type"]?.string {
        case "offer":
            offer = value["sdp"]?.string
            if offer != nil { readiness.observeOffer() }
        case "connection":
            readiness.observeConnection(value["detail"]?.string == "connected")
            if ["failed", "disconnected", "closed"].contains(value["detail"]?.string ?? "") { failed("RTC_DISCONNECTED") }
        case "channel":
            let state = value["detail"]?.string ?? ""
            readiness.observeChannel(state == "open")
            if ["closing", "closed", "2", "3"].contains(state) { failed("RTC_CHANNEL_CLOSED") }
        case "error": failed(value["code"]?.string == "RTC_NATIVE_EVENT_INVALID" ? "RTC_NATIVE_EVENT_INVALID" : "RTC_MEDIA_FAILED")
        default: break
        }
    }
    private func receive(_ event: [String: JSONValue]) {
        switch RuntimeSignal.route(event, for: identity) {
        case .ignore: break
        case .failure(let code): failed(code)
        case .closed(let value):
            receipt = value
            let unexpected = startEvidence.observeTerminal()
            if !closing, unexpected { failed("LIVE_CLOSED_UNEXPECTEDLY") }
        case .payload(let value): payload(value, source: .sideband)
        }
    }
    private func payload(_ value: [String: JSONValue], source: LiveReadiness.Source) {
        let signal = readiness.observePayload(value, source: source)
        guard !closing, !readiness.isClosing else { return }
        switch signal {
        case .invalid: failed("LIVE_READINESS_EVENT_INVALID")
        case .closed: failed("LIVE_CLOSED_UNEXPECTEDLY")
        case .providerError: failed("LIVE_PROVIDER_FAILED")
        default: break
        }
    }
}
