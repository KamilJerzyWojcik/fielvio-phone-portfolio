import Foundation
import Combine
import OSLog

@MainActor
protocol CallTranslationHandling: AnyObject {
    func start(source: String, target: String, voice: String, context: CallContext?,
               onOutgoing: @escaping @Sendable (Data) -> Void,
               onFailure: @escaping @Sendable (String) -> Void) async throws
    func setConnected(_ connected: Bool)
    func setRinging(_ ringing: Bool)
    func markAnswered()
    func setTranslationStatusHandler(_ handler: @escaping @MainActor (CallTranslationStatus) -> Void)
    func setAudioAvailabilityHandler(_ handler: @escaping @Sendable (Bool) -> Void)
    func retryTranslation()
    func retryAudio()
    func receiveRemotePCM(_ data: Data)
    func setMuted(_ muted: Bool)
    func setVolume(_ volume: CallVolume)
    func muteNow()
    func stop() async -> String?
    var audioDiagnostics: CallAudioDiagnostics? { get }
}
extension CallTranslationHandling {
    var audioDiagnostics: CallAudioDiagnostics? { nil }
    func setRinging(_ ringing: Bool) {}
    func markAnswered() {}
    func setTranslationStatusHandler(_ handler: @escaping @MainActor (CallTranslationStatus) -> Void) {}
    func setAudioAvailabilityHandler(_ handler: @escaping @Sendable (Bool) -> Void) {}
    func retryTranslation() {}
    func retryAudio() {}
}
extension CallTranslationBridge: CallTranslationHandling {}

enum CallingServiceReadiness: Equatable {
    case unchecked, needsSetup, verified, retry
}

/// Owns one outbound call. UI, carrier transport and translation never own each
/// other's lifetime. A generation fence rejects callbacks from earlier calls.
@MainActor
final class CallModel: CallingScreenModel {
    private static let setupLog = Logger(subsystem: "pl.fielvio.phone", category: "CallingSetup")
    private static let devicePhoneNumberKey = "calling.devicePhoneNumber"
    private enum SetupStep: String { case manualVerification, authorization, numberConfirmation, disconnect, savedConnection }

    @Published private(set) var phoneNumber = ""
    @Published private(set) var devicePhoneNumber: String?
    @Published private(set) var contactName: String?
    @Published private(set) var sourceLanguage = "en"
    @Published private(set) var targetLanguage = "pl"
    @Published private(set) var serviceURL = ""
    @Published private(set) var hasSavedAccessCode = false
    @Published private(set) var serviceBusy = false
    @Published private(set) var active = false
    @Published private(set) var isMuted = false
    @Published private(set) var volume: CallVolume = .standard
    @Published private(set) var selectedContextID: UUID?
    let contexts: CallContextStore
    @Published private(set) var elapsedSeconds = 0
    @Published private(set) var phaseKey: MobileStringKey = .callsReady
    @Published private(set) var errorKey: MobileStringKey?
    @Published private(set) var translationStatus: CallTranslationStatus = .ready
    @Published private(set) var audioInterrupted = false
    @Published private(set) var telnyxPhoneNumbers: [String]?
    @Published private(set) var telnyxError: MobileStringKey?
    @Published private var telnyxConfiguration: CallServiceConfiguration?
    @Published private(set) var serviceReadiness: CallingServiceReadiness = .unchecked
    var canConnectTelnyx: Bool { telnyxEndpoint != nil }
    var outgoingPhoneNumber: String? { telnyxConfiguration?.isCurrent == true ? telnyxConfiguration?.fromNumber : nil }
    var isConfigured: Bool { currentConfiguration != nil }
    var blocksDialing: Bool { carrierClosureFailure != nil || needsLocalCleanup }
    var canRetryCallCleanup: Bool { needsLocalCleanup && cleanup == nil }
    var canRetryCallStatus: Bool { !active && recoverable && carrierClosureFailure != nil && cleanup == nil }
    var onChange: (() -> Void)?
    var onServiceRecheck: (() -> Void)?
    var startUnavailable: () -> MobileStringKey? = { .sessionExpired }
    var selectedVoice: () -> String = { "sol" }
    var makeBridge: (() -> any CallTranslationHandling)?
    private(set) var lastFailureCode: String?

    private let storage: any CallConfigurationStorage
    private let telnyxStorage: any CallConfigurationStorage
    private let telnyxEndpoint: URL?
    private let authorizeTelnyx: (URL) async throws -> [CallServiceConfiguration]
    private let confirmTelnyx: (CallServiceConfiguration) async throws -> CallServiceConfiguration
    private let renewTelnyx: (CallServiceConfiguration) async throws -> CallServiceConfiguration
    private let revokeTelnyx: (CallServiceConfiguration) async throws -> Void
    private var telnyxChoices: [CallServiceConfiguration] = []
    private var telnyxExpiryTask: Task<Void, Never>?
    private var recheckAfterCall = false
    private var disconnectPending: Bool {
        get { defaults.bool(forKey: "calling.telnyx.disconnectPending") }
        set { defaults.set(newValue, forKey: "calling.telnyx.disconnectPending") }
    }
    private let makeGateway: () -> any CallGateway
    private let verify: (CallServiceConfiguration) async throws -> Void
    private let defaults: UserDefaults
    private var codes: Set<String> = []
    private var configuration: CallServiceConfiguration?
    private var currentConfiguration: CallServiceConfiguration? {
        if canConnectTelnyx { return !disconnectPending && telnyxConfiguration?.isCurrent == true ? telnyxConfiguration : nil }
        return configuration
    }
    private var bridge: (any CallTranslationHandling)?
    private var gateway: (any CallGateway)?
    private var generation = UUID()
    private var preparation: Task<Void, Never>?
    private var cleanup: Task<Void, Never>?
    private var timer: Task<Void, Never>?
    private var setupTimeout: Task<Void, Never>?
    private var setupTask: Task<Void, Never>?
    private var setupID: UUID?
    private var connectedAt: ContinuousClock.Instant?
    private var carrierMediaAvailable = false
    private var recoverable = false
    private var carrierReceipt: CallGatewayEnd?
    private var checkedSavedCall = false
    private var carrierClosureFailure: String?
    private var translationClosureFailure: String?
    private var failureBeforeClosure: (key: MobileStringKey?, code: String?)?
    private var closureFailure: String? { translationClosureFailure ?? carrierClosureFailure }
    private var needsLocalCleanup: Bool { translationClosureFailure == "CALL_AUDIO_STOP_FAILED" }

    init(storage: any CallConfigurationStorage = CallServiceCredentials(),
         defaults: UserDefaults = .standard,
         contexts: CallContextStore? = nil,
         gatewayFactory: @escaping () -> any CallGateway = { CallGatewayTransport() },
         verify: @escaping (CallServiceConfiguration) async throws -> Void = CallGatewayTransport.verify,
         telnyxEndpoint: URL? = TelnyxAuthorization.configuredEndpoint(),
         telnyxStorage: any CallConfigurationStorage = CallServiceCredentials(account: "telnyx"),
         authorizeTelnyx: @escaping (URL) async throws -> [CallServiceConfiguration] = {
             try await TelnyxAuthorization().connect(to: $0)
         },
         confirmTelnyx: @escaping (CallServiceConfiguration) async throws -> CallServiceConfiguration = TelnyxAuthorization.confirm,
         renewTelnyx: @escaping (CallServiceConfiguration) async throws -> CallServiceConfiguration = TelnyxAuthorization.renew,
         revokeTelnyx: @escaping (CallServiceConfiguration) async throws -> Void = TelnyxAuthorization.disconnect) {
        self.storage = storage; self.defaults = defaults; makeGateway = gatewayFactory; self.verify = verify
        self.contexts = contexts ?? CallContextStore()
        self.telnyxEndpoint = telnyxEndpoint; self.authorizeTelnyx = authorizeTelnyx
        self.telnyxStorage = telnyxStorage; self.confirmTelnyx = confirmTelnyx
        self.renewTelnyx = renewTelnyx; self.revokeTelnyx = revokeTelnyx
        devicePhoneNumber = defaults.string(forKey: Self.devicePhoneNumberKey).flatMap(CallPhoneNumber.normalized)
        if let saved = defaults.dictionary(forKey: "calling.volume") {
            volume = CallVolume(lector: saved["lector"] as? Double, original: saved["original"] as? Double)
        }
        do {
            configuration = try storage.load()
            serviceURL = configuration?.baseURL.absoluteString ?? ""
            hasSavedAccessCode = configuration != nil
        } catch { errorKey = .callsConnectionFailed }
        do {
            if let saved = try telnyxStorage.load(), saved.baseURL == telnyxEndpoint,
               saved.fromNumber != nil, saved.expiresAt != nil, saved.selectionExpiresAt == nil {
                telnyxConfiguration = saved
            }
        } catch { telnyxError = .callsTelnyxConnectionFailed }
    }

    func setSupportedLanguages(_ codes: Set<String>) {
        guard !active else { return }
        self.codes = codes
        let source = defaults.string(forKey: "calling.source") ?? "en"
        let target = defaults.string(forKey: "calling.target") ?? "pl"
        if codes.contains(source), codes.contains(target), source != target {
            sourceLanguage = source; targetLanguage = target
        }
    }
    func setDestination(number: String, displayName: String?) {
        guard !active else { return }
        phoneNumber = number; contactName = displayName
        if !blocksDialing { errorKey = nil }
    }

    func setDevicePhoneNumber(_ number: String?) {
        guard !active else { return }
        let normalized = number.flatMap(CallPhoneNumber.normalized)
        guard (number == nil || normalized != nil), normalized != devicePhoneNumber else { return }
        devicePhoneNumber = normalized
        defaults.set(normalized, forKey: Self.devicePhoneNumberKey)
        if errorKey == .callsSameDeviceNotice { errorKey = nil }
    }

    func dismissCallError() {
        guard !active, !blocksDialing else { return }
        errorKey = nil
    }

    func selectSourceLanguage(_ value: String) {
        guard !active, codes.contains(value) else { return }
        let old = sourceLanguage; sourceLanguage = value
        if targetLanguage == value { targetLanguage = old }
        persistLanguages()
    }
    func selectTargetLanguage(_ value: String) {
        guard !active, codes.contains(value), value != sourceLanguage else { return }
        targetLanguage = value; persistLanguages()
    }
    private func persistLanguages() {
        defaults.set(sourceLanguage, forKey: "calling.source")
        defaults.set(targetLanguage, forKey: "calling.target")
    }

    func selectContext(_ id: UUID?) {
        guard !active else { return }
        selectedContextID = contexts.context(with: id)?.id
    }

    func setVolume(_ value: CallVolume) {
        guard volume != value else { return }
        volume = value
        bridge?.setVolume(value)
        defaults.set(["lector": value.lector, "original": value.original], forKey: "calling.volume")
    }

    func configureService(url: String, accessCode: String) {
        guard !active, !serviceBusy else { return }
        guard let endpoint = CallServiceEndpoint.validate(url) else { errorKey = .callsConnectionFailed; return }
        // A blank code can retain a credential only for the exact same origin.
        let supplied = accessCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = supplied.isEmpty && endpoint == configuration?.baseURL ? configuration?.accessCode : supplied
        guard let secret, !secret.isEmpty, secret.count <= 512,
              !secret.contains(where: { $0.isNewline }) else { errorKey = .callsConnectionFailed; return }
        let proposed = CallServiceConfiguration(baseURL: endpoint, accessCode: secret)
        errorKey = nil
        runServiceSetup(.manualVerification) {
            try await self.verify(proposed)
            try Task.checkCancellation()
            try self.storage.save(proposed)
            self.configuration = proposed
            self.serviceURL = endpoint.absoluteString
            self.hasSavedAccessCode = true
            self.serviceReadiness = .verified
        } onFailure: { error in
            self.errorKey = Self.setupMessage(error, fallback: .callsConnectionFailed)
        }
    }

    func connectTelnyx() {
        guard !active, !serviceBusy, let telnyxEndpoint else { return }
        telnyxError = nil
        telnyxChoices = []
        telnyxPhoneNumbers = nil
        runServiceSetup(.authorization) {
            let choices = try await self.authorizeTelnyx(telnyxEndpoint)
            try Task.checkCancellation()
            self.telnyxChoices = choices
            self.telnyxPhoneNumbers = choices.compactMap(\.fromNumber)
        } onFailure: { error in
            self.telnyxError = Self.setupMessage(error, fallback: .callsTelnyxConnectionFailed)
        }
    }

    private func runServiceSetup(_ step: SetupStep, operation: @escaping () async throws -> Void,
                                 onFailure: @escaping (Error) -> Void) {
        let id = UUID()
        setupID = id
        serviceBusy = true
        setupTask = Task { [weak self] in
            guard let self, setupID == id, !Task.isCancelled else { return }
            let start = ContinuousClock.now
            var result = "cancelled"
            defer {
                let elapsed = start.duration(to: .now).components
                let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
                Self.setupLog.info("step=\(step.rawValue, privacy: .public) result=\(result, privacy: .public) duration_ms=\(milliseconds, privacy: .public)")
                if setupID == id { finishServiceSetup() }
            }
            do {
                try await operation()
                if setupID == id, !Task.isCancelled { result = "completed" }
            }
            catch {
                guard setupID == id, !Task.isCancelled, !(error is CancellationError) else { return }
                result = "failed"
                onFailure(error)
            }
        }
    }

    func cancelServiceSetup() {
        let task = setupTask
        let abandoned = telnyxChoices.first(where: \.isRenewable)
        telnyxChoices = []
        telnyxPhoneNumbers = nil
        telnyxError = nil
        finishServiceSetup()
        task?.cancel()
        if let abandoned {
            let revoke = revokeTelnyx
            Task { try? await revoke(abandoned) }
        }
    }

    private func finishServiceSetup() {
        setupID = nil
        setupTask = nil
        serviceBusy = false
    }

    private static func setupMessage(_ error: Error, fallback: MobileStringKey) -> MobileStringKey {
        switch (error as? RuntimeFailure)?.code {
        case "CALLS_TELNYX_AUTH_TIMEOUT": return .callsTelnyxTimedOut
        case "CALLS_ACCESS_REJECTED", "TELNYX_REAUTH_REQUIRED": return .callsServiceAccessRejected
        default:
            return error is URLError ? .networkError : fallback
        }
    }

    func selectTelnyxNumber(_ number: String) {
        guard !active, !serviceBusy else { return }
        guard let selected = telnyxChoices.first(where: { $0.fromNumber == number && $0.isSelectable }) else {
            telnyxChoices = []
            telnyxPhoneNumbers = nil
            telnyxError = .callsTelnyxConnectionFailed
            return
        }
        telnyxError = nil
        runServiceSetup(.numberConfirmation) {
            let approved = selected.selectionExpiresAt == nil ? selected : try await self.confirmTelnyx(selected)
            try Task.checkCancellation()
            try await self.verify(approved)
            try Task.checkCancellation()
            try self.publishTelnyx(approved)
            self.telnyxChoices = []
            self.telnyxPhoneNumbers = nil
            self.errorKey = nil
        } onFailure: { error in
            let code = (error as? RuntimeFailure)?.code
            if code == "TELNYX_REAUTH_REQUIRED" || code == "CALLS_ACCESS_REJECTED" || code == "CALLS_TELNYX_SELECTION_REJECTED" {
                self.telnyxChoices = []
                self.telnyxPhoneNumbers = nil
            }
            self.telnyxError = Self.setupMessage(error, fallback: .callsTelnyxConnectionFailed)
        }
    }

    func disconnectTelnyx() {
        guard !active, !serviceBusy else { return }
        disconnectPending = true
        telnyxExpiryTask?.cancel()
        serviceReadiness = .unchecked
        telnyxError = nil
        runServiceSetup(.disconnect) {
            if let existing = self.telnyxConfiguration, existing.isRenewable { try await self.revokeTelnyx(existing) }
            try Task.checkCancellation()
            try self.telnyxStorage.clear()
            self.telnyxConfiguration = nil
            self.disconnectPending = false
            self.telnyxChoices = []
            self.telnyxPhoneNumbers = nil
            self.serviceReadiness = .needsSetup
        } onFailure: { error in
            self.telnyxError = Self.setupMessage(error, fallback: .callsTelnyxConnectionFailed)
            self.serviceReadiness = .retry
        }
    }

    func checkSavedService() {
        guard !active, !blocksDialing, !serviceBusy, telnyxPhoneNumbers == nil else { return }
        if disconnectPending { disconnectTelnyx(); return }
        let candidate = canConnectTelnyx ? telnyxConfiguration : configuration
        guard let candidate, candidate.isCurrent || candidate.isRenewable else {
            serviceReadiness = .needsSetup
            return
        }
        if serviceReadiness != .verified || !candidate.isCurrent { serviceReadiness = .unchecked }
        telnyxError = nil
        runServiceSetup(.savedConnection) {
            var checked = candidate
            var renewalAttempted = false
            if candidate.isRenewable, let expires = candidate.expiresAt,
               expires.timeIntervalSinceNow <= 300, expires > Date() {
                // Best effort before expiry. A temporary renewal error may use the
                // current grant only if the gateway still verifies it now.
                renewalAttempted = true
                do { checked = try await self.renewTelnyx(candidate) }
                catch {
                    try Task.checkCancellation()
                    guard !Self.requiresLink(error) else { throw error }
                }
            } else if candidate.isRenewable, !candidate.isCurrent {
                renewalAttempted = true
                checked = try await self.renewTelnyx(candidate)
            }
            try Task.checkCancellation()
            do { try await self.verify(checked) }
            catch {
                guard candidate.isRenewable, !renewalAttempted,
                      (error as? RuntimeFailure)?.code == "CALLS_ACCESS_REJECTED" else { throw error }
                try Task.checkCancellation()
                checked = try await self.renewTelnyx(candidate)
                try await self.verify(checked)
            }
            try Task.checkCancellation()
            if self.canConnectTelnyx { try self.publishTelnyx(checked, previous: candidate) }
            else { self.serviceReadiness = .verified }
        } onFailure: { error in
            self.telnyxError = Self.setupMessage(error, fallback: .callsConnectionFailed)
            if Self.requiresLink(error) {
                if self.canConnectTelnyx { self.telnyxConfiguration = nil }
                self.serviceReadiness = .needsSetup
            } else {
                self.serviceReadiness = .retry
            }
        }
    }

    private static func requiresLink(_ error: Error) -> Bool {
        let code = (error as? RuntimeFailure)?.code
        return code == "TELNYX_REAUTH_REQUIRED" || code == "CALLS_ACCESS_REJECTED"
    }

    private func publishTelnyx(_ config: CallServiceConfiguration, previous: CallServiceConfiguration? = nil) throws {
        if previous?.expiresAt != config.expiresAt { try telnyxStorage.save(config) }
        telnyxConfiguration = config
        serviceReadiness = .verified
        scheduleTelnyxExpiry()
    }

    private func scheduleTelnyxExpiry() {
        telnyxExpiryTask?.cancel()
        guard let saved = telnyxConfiguration, let deadline = saved.expiresAt else { return }
        let remaining = deadline.timeIntervalSinceNow
        let delay = saved.isRenewable && remaining > 300 ? remaining - 300 : remaining
        telnyxExpiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, delay))) }
            catch { return }
            guard let self, telnyxConfiguration?.expiresAt == deadline else { return }
            if active { recheckAfterCall = true }
            else { onServiceRecheck?() }
        }
    }

    func startCall() {
        guard !active, !serviceBusy, !blocksDialing else { return }
        if let key = startUnavailable() { errorKey = key; return }
        guard let configuration = currentConfiguration else { errorKey = .callsServiceUnavailable; return }
        guard let number = CallPhoneNumber.normalized(phoneNumber) else { errorKey = .callsInvalidNumber; return }
        guard number != devicePhoneNumber else { errorKey = .callsSameDeviceNotice; return }
        guard codes.contains(sourceLanguage), codes.contains(targetLanguage), sourceLanguage != targetLanguage else {
            errorKey = .callsInvalidLanguages; return
        }
        guard let makeBridge else { errorKey = .runtimeUnavailable; return }
        let context = contexts.context(with: selectedContextID)
        selectedContextID = nil
        let id = UUID(); generation = id
        let translation = makeBridge(), transport = makeGateway()
        bridge = translation; gateway = transport
        active = true; isMuted = false; elapsedSeconds = 0; errorKey = nil; lastFailureCode = nil
        failureBeforeClosure = nil; carrierReceipt = nil; translationClosureFailure = nil; recoverable = false
        carrierMediaAvailable = false; translationStatus = .ready; audioInterrupted = false
        phaseKey = .callsConnecting; onChange?()
        let source = sourceLanguage, target = targetLanguage
        setupTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(100)) } catch { return }
            guard let self, generation == id, connectedAt == nil else { return }
            fail("CALLS_SETUP_TIMEOUT", generation: id, gatewayFailure: true)
        }
        preparation = Task { [weak self] in
            guard let self else { return }
            var connectingCarrier = false
            do {
                try await prepareAudio(translation, using: transport, generation: id, context: context)
                try Task.checkCancellation()
                guard generation == id else { return }
                connectingCarrier = true
                try await transport.connect(configuration: configuration, destination: number, source: source, target: target,
                                            onEvent: gatewayEvents(generation: id))
            } catch {
                if generation == id, active, cleanup == nil, !Task.isCancelled {
                    let code = (error as? RuntimeFailure)?.code
                        ?? (error is URLError ? "NETWORK_REQUEST_FAILED" : "CALLS_START_FAILED")
                    fail(code, generation: id, gatewayFailure: connectingCarrier)
                }
            }
            if generation == id { preparation = nil }
        }
    }

    private func gatewayEvents(generation id: UUID) -> @Sendable (CallGatewayMessage) -> Void {
        { [weak self] event in Task { @MainActor in self?.receive(event, generation: id) } }
    }

    private func prepareAudio(_ translation: any CallTranslationHandling, using transport: any CallGateway,
                              generation id: UUID, context: CallContext?) async throws {
        translation.setVolume(volume)
        translation.setTranslationStatusHandler { [weak self] status in
            guard let self, self.generation == id, self.active, self.cleanup == nil else { return }
            self.translationStatus = status
        }
        translation.setAudioAvailabilityHandler { [weak self] available in
            Task { @MainActor in
                guard let self, self.generation == id, self.active, self.cleanup == nil else { return }
                self.audioInterrupted = !available
            }
        }
        if connectedAt != nil { translation.markAnswered() }
        try await translation.start(source: sourceLanguage, target: targetLanguage, voice: selectedVoice(), context: context,
            onOutgoing: { data in Task { await transport.sendMixedPCM(data) } },
            onFailure: { [weak self] code in Task { @MainActor in self?.fail(code, generation: id, gatewayFailure: false) } })
        try Task.checkCancellation()
        guard generation == id, active, cleanup == nil else { return }
        if connectedAt != nil { translation.markAnswered() }
        translation.setRinging(phaseKey == .callsRinging)
        translation.setMuted(isMuted)
        translation.setConnected(carrierMediaAvailable)
    }

    /// A saved call is checked before the account/setup gates can authorize a new dial.
    func restoreCallIfNeeded() {
        guard !checkedSavedCall, !active else { return }
        checkedSavedCall = true
        let transport = makeGateway(), id = UUID()
        generation = id; gateway = transport; active = true; recoverable = true
        phaseKey = .callsRecovering
        Task { [weak self] in
            guard let self else { return }
            do {
                if try await transport.restore(onEvent: gatewayEvents(generation: id)) { return }
                guard generation == id, cleanup == nil, phaseKey == .callsRecovering else { return }
                gateway = nil; active = false; recoverable = false; phaseKey = .callsReady
                onServiceRecheck?()
            } catch {
                guard generation == id, cleanup == nil else { return }
                carrierClosureFailure = "HANGUP_UNCONFIRMED"
                errorKey = .callsClosureUnconfirmed
                active = false; phaseKey = .callsFailed
            }
        }
    }

    func retryCallStatus() {
        guard canRetryCallStatus else { return }
        let previous = gateway; gateway = nil
        checkedSavedCall = false
        carrierClosureFailure = nil
        errorKey = nil
        Task { await previous?.release() }
        restoreCallIfNeeded()
    }

    private func restoreAudioIfNeeded(generation id: UUID) {
        guard recoverable, bridge == nil, preparation == nil, let gateway, let makeBridge else { return }
        let translation = makeBridge()
        bridge = translation
        preparation = Task { [weak self] in
            guard let self else { return }
            do { try await prepareAudio(translation, using: gateway, generation: id, context: nil) }
            catch {
                if generation == id, active, cleanup == nil, !Task.isCancelled { audioInterrupted = true }
            }
            if generation == id { preparation = nil }
        }
    }

    private func receive(_ event: CallGatewayMessage, generation id: UUID) {
        guard generation == id else { return }
        switch event {
        case .ended(let receipt): acceptCarrierEnd(receipt); return
        case .termination(let confirmed): acceptCarrierEnd(CallGatewayEnd(confirmed: confirmed)); return
        default: break
        }
        guard active, cleanup == nil, phaseKey != .callsEnding else { return }
        switch event {
        case .audio(let data):
            if carrierMediaAvailable { bridge?.receiveRemotePCM(data) }
        case .failure(let code): fail(code, generation: id, gatewayFailure: true)
        case .state(let state):
            if state == .ended { acceptCarrierEnd(CallGatewayEnd(confirmed: false)) }
            else { applyProgress(CallGatewayProgress(state: state), generation: id) }
        case .progress(let progress): applyProgress(progress, generation: id)
        case .reconnecting:
            bridge?.setRinging(false)
            applyMediaAvailability(false)
            phaseKey = .callsRecovering
        case .ended, .termination: break
        }
    }

    private func applyProgress(_ progress: CallGatewayProgress, generation id: UUID) {
        recoverable = recoverable || progress.recoverable
        if progress.ending {
            bridge?.setRinging(false); bridge?.muteNow()
            phaseKey = .callsEnding
            return
        }
        if progress.answered || progress.state == .connected {
            if connectedAt == nil {
                connectedAt = .now; setupTimeout?.cancel(); setupTimeout = nil
                bridge?.markAnswered()
                timer = Task { [weak self] in
                    while !Task.isCancelled {
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                        guard let self, generation == id, let started = connectedAt else { return }
                        elapsedSeconds = Int(started.duration(to: .now).components.seconds)
                    }
                }
            }
            bridge?.setRinging(false)
            if progress.mediaAvailable, phaseKey == .callsRecovering { errorKey = nil }
            phaseKey = progress.mediaAvailable ? .callsConnected : .callsConnectingAudio
            applyMediaAvailability(progress.mediaAvailable)
            restoreAudioIfNeeded(generation: id)
        } else if progress.state == .ringing, connectedAt == nil {
            phaseKey = .callsRinging; bridge?.setRinging(true)
        }
    }

    private func applyMediaAvailability(_ available: Bool) {
        if carrierMediaAvailable != available {
            carrierMediaAvailable = available
            bridge?.setConnected(available)
        }
    }

    private func fail(_ code: String, generation id: UUID, gatewayFailure: Bool) {
        guard generation == id, active, cleanup == nil, phaseKey != .callsEnding else { return }
        lastFailureCode = code
        if connectedAt != nil && !gatewayFailure {
            if code.hasPrefix("CALL_AUDIO_") || code.hasPrefix("CALL_MICROPHONE_") || code.hasPrefix("CALL_PLAYBACK_") {
                audioInterrupted = true
            } else { translationStatus = .interrupted }
            return
        }
        errorKey = MobileErrorMessage.callKey(for: code, fromGateway: gatewayFailure)
        if recoverable && gatewayFailure && code != "CALLS_SETUP_TIMEOUT" {
            bridge?.setRinging(false)
            applyMediaAvailability(false)
            phaseKey = .callsRecovering
        } else {
            finishCall(requestHangup: true)
        }
    }

    func retryTranslation() { if active { bridge?.retryTranslation() } }
    func retryAudio() { if active { bridge?.retryAudio() } }

    func toggleMute() {
        guard active, phaseKey == .callsConnected else { return }
        isMuted.toggle(); bridge?.setMuted(isMuted)
    }

    func endCall() {
        finishCall(requestHangup: active)
    }

    private func acceptCarrierEnd(_ receipt: CallGatewayEnd) {
        guard active || carrierClosureFailure != nil || cleanup != nil else { return }
        guard carrierReceipt?.confirmed != true, carrierReceipt?.canRelease != true else { return }
        carrierReceipt = receipt
        if let failure = receipt.failureCode {
            failureBeforeClosure = (MobileErrorMessage.callKey(for: failure, fromGateway: true), failure)
        }
        if active, cleanup == nil {
            finishCall(requestHangup: false)
        } else if cleanup == nil && (receipt.confirmed || receipt.canRelease) {
            carrierClosureFailure = nil
            let transport = gateway; gateway = nil
            Task { await transport?.release() }
            showCleanupOutcome()
            onServiceRecheck?()
        }
    }

    /// Synchronous local silence precedes asynchronous cleanup. A carrier receipt
    /// closes the local graph without issuing a second hangup command.
    private func finishCall(requestHangup: Bool) {
        guard active || canRetryCallCleanup, cleanup == nil else { return }
        if failureBeforeClosure == nil { failureBeforeClosure = (errorKey, lastFailureCode) }
        let translation = bridge, transport = gateway, pending = preparation
        translation?.setRinging(false)
        translation?.muteNow()
        preparation?.cancel(); setupTimeout?.cancel(); timer?.cancel()
        preparation = nil; setupTimeout = nil; timer = nil; connectedAt = nil
        carrierMediaAvailable = false
        phaseKey = .callsEnding; isMuted = true
        cleanup = Task { [weak self] in
            async let carrierStopped = requestHangup ? transport?.stop() : nil
            let translationFailure = await translation?.stop()
            await pending?.value
            let confirmed = await carrierStopped
            let carrierAudio = await transport?.audioDiagnosticSnapshot()
            guard let self else { return }
            if carrierReceipt?.confirmed == true || carrierReceipt?.canRelease == true || confirmed == true {
                carrierClosureFailure = nil
            } else if confirmed == false || carrierReceipt != nil {
                carrierClosureFailure = "HANGUP_UNCONFIRMED"
            }
            if !recoverable || carrierClosureFailure == nil {
                gateway = nil
                if !requestHangup { Task { await transport?.release() } }
            }
            translationClosureFailure = translationFailure
            if !needsLocalCleanup { bridge = nil }
            active = false
            isMuted = false
            translationStatus = .ready; audioInterrupted = false
            showCleanupOutcome()
            if transport != nil {
                CallAudioDiagnostics.log(audio: translation?.audioDiagnostics, gateway: carrierAudio, outcome: errorKey)
                Self.setupLog.info("callEnd reason=\(self.carrierReceipt?.reason ?? "unknown", privacy: .public) initialFailure=\(self.failureBeforeClosure?.code ?? "none", privacy: .public) carrierPending=\(self.carrierClosureFailure != nil, privacy: .public) audioClosure=\(translationFailure ?? "none", privacy: .public)")
            }
            cleanup = nil; onChange?()
            if recheckAfterCall || errorKey == .callsServiceAccessRejected || errorKey == .sessionExpired {
                recheckAfterCall = false
                onServiceRecheck?()
            }
        }
    }

    private func showCleanupOutcome() {
        lastFailureCode = closureFailure ?? failureBeforeClosure?.code
        if carrierClosureFailure != nil { errorKey = .callsClosureUnconfirmed }
        else if needsLocalCleanup { errorKey = .callsLocalAudioCleanup }
        else { errorKey = failureBeforeClosure?.key }

        if errorKey != nil { phaseKey = .callsFailed }
        else if carrierReceipt?.reason == "REMOTE_END" { phaseKey = .callsRemoteEnded }
        else if carrierReceipt?.reason == "CARRIER_LIMIT" { phaseKey = .callsCarrierLimit }
        else if carrierReceipt?.reason == "PHONE_DISCONNECTED" { phaseKey = .callsOfflineEnded }
        else if carrierReceipt?.canRelease == true, carrierReceipt?.confirmed != true { phaseKey = .callsReceiptExpired }
        else { phaseKey = .callsEnded }
    }
    /// Capture one attempt synchronously so the signout action silences audio
    /// immediately and cannot accidentally retry a fast failure when its task runs.
    func beginSignOut() -> Task<Void, Error> {
        if active && (connectedAt != nil || phaseKey == .callsRecovering || phaseKey == .callsEnding) {
            return Task { throw RuntimeFailure(code: "CALLS_END_BEFORE_SIGN_OUT") }
        }
        selectedContextID = nil
        cancelServiceSetup()
        endCall()
        let attempt = cleanup
        return Task { [self] in
            await attempt?.value
            if blocksDialing, let closureFailure { throw RuntimeFailure(code: closureFailure) }
        }
    }
    func finishForSignOut() async throws {
        try await beginSignOut().value
    }
}
