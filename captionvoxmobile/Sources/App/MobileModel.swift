import Foundation
import SwiftUI

/// Composes the OpenAI account with the outbound call lifecycle.
@MainActor
final class MobileModel: MobileScreenModel {
    let calls: CallModel
    private let services: MobileServices
    private let authentication: MobileAuthentication
    private let defaults: UserDefaults
    private var compositionFailure: String?
    private var signOutTask: Task<Void, Never>?
    private var readinessTask: Task<Void, Never>?
    private var readinessGeneration = UUID()
    private var accountNeedsRenewal = false

    @Published private(set) var signOutBusy = false
    @Published private(set) var accountCheckBusy = false
    @Published private(set) var languages: [LanguageRegistry.Language] = []
    @Published private(set) var voice: String
    @Published private(set) var voiceNames: [String]
    @Published private var actionFailure: String?
    @Published private var accountVerified = false
    @Published private var accountCheckFailure: String?

    var signedIn: Bool { authentication.signedIn }
    var onboarding: MobileOnboardingState {
        if calls.active || calls.blocksDialing { return .ready }
        if !signedIn { return .login }
        if accountCheckFailure != nil { return .retry }
        if !accountVerified { return .checking }
        switch calls.serviceReadiness {
        case .unchecked: return .checking
        case .retry: return .retry
        case .verified: return .ready
        case .needsSetup:
            return calls.telnyxPhoneNumbers?.isEmpty == false ? .chooseNumber : .connectTelnyx
        }
    }
    var loginBusy: Bool { authentication.loginBusy }
    var deviceCode: String? { authentication.deviceCode }
    var errorCode: String? { compositionFailure ?? accountCheckFailure ?? actionFailure ?? authentication.errorCode }
    var statusKey: MobileStringKey {
        if let failure = compositionFailure ?? accountCheckFailure ?? actionFailure { return MobileErrorMessage.key(for: failure) }
        if signOutBusy { return .signingOut }
        return authentication.statusKey
    }

    convenience init() { self.init(services: .calling) }

    init(services: MobileServices, defaults: UserDefaults = .standard, callModel: CallModel? = nil) {
        self.services = services
        self.defaults = defaults
        calls = callModel ?? CallModel(defaults: defaults)
        authentication = MobileAuthentication(runtime: services.runtime, credentials: services.credentials,
            authBrowser: services.authBrowser, waitForAuthConfirmation: services.waitForAuthConfirmation,
            runtimeAvailable: services.runtimeAvailable)
        let saved = defaults.string(forKey: "calling.voice") ?? "sol"
        voice = saved
        voiceNames = Array(Set(["sol", saved])).sorted()

        do {
            let (registry, catalog) = try services.resources()
            languages = registry.languages
            calls.setSupportedLanguages(Set(languages.map(\.code)))
            let account = authentication
            calls.makeBridge = { CallTranslationBridge(credentials: { try await account.freshCredentials() }, catalog: catalog) }
            do { try authentication.restore() }
            catch { actionFailure = (error as? RuntimeFailure)?.code ?? "RESOURCE_OR_KEYCHAIN_FAILURE" }
        } catch { compositionFailure = (error as? RuntimeFailure)?.code ?? "RESOURCE_OR_KEYCHAIN_FAILURE" }

        authentication.onChange = { [weak self] state in
            guard let self else { return }
            objectWillChange.send()
            if state.signedIn && !accountVerified && !signOutBusy { checkOnboarding() }
        }
        calls.startUnavailable = { [weak self] in
            guard let self, signedIn else { return .sessionExpired }
            if signOutBusy { return .signingOut }
            if compositionFailure != nil || !services.runtimeAvailable || !services.mediaAvailable { return .runtimeUnavailable }
            guard accountVerified, readinessTask == nil, calls.serviceReadiness == .verified else { return .callsServiceUnavailable }
            return nil
        }
        calls.onServiceRecheck = { [weak self] in
            guard let self else { return }
            if calls.errorKey == .sessionExpired { accountNeedsRenewal = true }
            checkOnboarding()
        }
        calls.selectedVoice = { [weak self] in self?.voice ?? "sol" }
        Task { [weak self] in await self?.readVoices() }
    }

    func retryOnboarding() { checkOnboarding() }

    func checkOnboarding() {
        guard signedIn, !signOutBusy, readinessTask == nil,
              !calls.active, !calls.blocksDialing, !calls.serviceBusy, calls.telnyxPhoneNumbers == nil else { return }
        let attempt = UUID()
        readinessGeneration = attempt
        accountCheckFailure = nil
        accountCheckBusy = true
        readinessTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if readinessGeneration == attempt {
                    readinessTask = nil
                    accountCheckBusy = false
                }
            }
            if accountNeedsRenewal {
                clearExpiredAccount()
                return
            }
            do {
                _ = try await authentication.freshCredentials()
                try Task.checkCancellation()
                guard readinessGeneration == attempt else { return }
                accountVerified = true
                calls.checkSavedService()
            } catch {
                guard readinessGeneration == attempt, !Task.isCancelled else { return }
                accountVerified = false
                let code = (error as? RuntimeFailure)?.code ?? "NETWORK_REQUEST_FAILED"
                if MobileErrorMessage.key(for: code) == .sessionExpired || code == "ACCESS_DENIED" {
                    clearExpiredAccount()
                } else {
                    accountCheckFailure = code
                }
            }
        }
    }

    private func clearExpiredAccount() {
        accountNeedsRenewal = true
        accountVerified = false
        do {
            try authentication.clear()
            accountNeedsRenewal = false
            actionFailure = "AUTH_EXPIRED"
            calls.dismissCallError()
        } catch {
            accountCheckFailure = (error as? RuntimeFailure)?.code ?? "RESOURCE_OR_KEYCHAIN_FAILURE"
        }
    }

    private func readVoices() async {
        guard services.runtimeAvailable, let result = try? await services.runtime.request("capabilities"),
              case .array(let entries) = result["voices"] else { return }
        let names = entries.compactMap { $0.string ?? $0.object?["id"]?.string }
        guard !names.isEmpty else { return }
        voiceNames = names
        if !names.contains(voice) { voice = names.contains("sol") ? "sol" : names[0] }
    }

    func selectVoice(_ value: String) {
        guard !calls.active, !signOutBusy, voiceNames.contains(value) else { return }
        voice = value
        defaults.set(value, forKey: "calling.voice")
    }

    func signIn() {
        guard !loginBusy, !signOutBusy, !signedIn else { return }
        actionFailure = nil
        calls.dismissCallError()
        authentication.signIn()
    }
    func completeLogin() {
        guard !signOutBusy else { return }
        authentication.completeLogin()
    }
    func cancelLogin() {
        if !signedIn { actionFailure = nil }
        authentication.cancelLogin()
    }
    func signOut() {
        guard signedIn, !signOutBusy else { return }
        signOutBusy = true
        actionFailure = nil
        readinessGeneration = UUID()
        readinessTask?.cancel()
        readinessTask = nil
        accountCheckBusy = false
        authentication.cancelLogin()
        let closure = calls.beginSignOut()
        signOutTask = Task { [weak self] in
            guard let self else { return }
            defer { signOutBusy = false; signOutTask = nil }
            do {
                try await closure.value
                try authentication.clear()
                accountVerified = false
                accountNeedsRenewal = false
                accountCheckFailure = nil
                calls.dismissCallError()
            } catch { actionFailure = (error as? RuntimeFailure)?.code ?? "CALLS_TRANSLATION_FAILED" }
        }
    }
}
