import Foundation

/// Owns account persistence and the device-code authorization lifecycle.
/// Session cleanup remains with the caller, which must finish it before clear().
@MainActor
final class MobileAuthentication {
    struct State: Equatable {
        var signedIn = false
        var loginBusy = false
        var deviceCode: String?
        var verificationURL: URL?
        var errorCode: String?
        var statusKey: MobileStringKey = .signedOut
    }

    private(set) var state = State()
    var onChange: ((State) -> Void)?
    var signedIn: Bool { state.signedIn }
    var loginBusy: Bool { state.loginBusy }
    var deviceCode: String? { state.deviceCode }
    var verificationURL: URL? { state.verificationURL }
    var errorCode: String? { state.errorCode }
    var statusKey: MobileStringKey { state.statusKey }

    private let runtime: any MobileRuntime
    private let store: any MobileCredentials
    private let authBrowser: any MobileAuthBrowser
    private let waitForAuthConfirmation: @Sendable () async throws -> Void
    private let runtimeAvailable: Bool
    private let now: () -> Date
    private var credentials: ChatGPTCredentials?
    private var authorization: [String: JSONValue] = [:]
    private var generation: UInt64 = 0
    private var loginTask: Task<Void, Never>?
    private var confirmationTask: Task<Void, Never>?

    init(runtime: any MobileRuntime, credentials: any MobileCredentials,
         authBrowser: any MobileAuthBrowser,
         waitForAuthConfirmation: @escaping @Sendable () async throws -> Void,
         runtimeAvailable: Bool, now: @escaping () -> Date = { Date() }) {
        self.runtime = runtime; store = credentials; self.authBrowser = authBrowser
        self.waitForAuthConfirmation = waitForAuthConfirmation
        self.runtimeAvailable = runtimeAvailable; self.now = now
    }

    /// Called after the caller has loaded its resources and preferences.
    func restore() throws {
        let restored = try store.load()
        credentials = restored
        update {
            $0.signedIn = restored != nil
            $0.statusKey = restored == nil ? .signedOut : .ready
        }
    }

    func signIn() {
        guard !loginBusy, !signedIn else { return }
        guard runtimeAvailable else {
            update { $0.errorCode = "RUNTIME_UNAVAILABLE"; $0.statusKey = .runtimeUnavailable }
            return
        }
        generation &+= 1
        let attempt = generation
        update { $0.loginBusy = true; $0.errorCode = nil }
        loginTask = Task { [weak self] in
            guard let self else { return }
            defer { finishTask(attempt: attempt) }
            do {
                let challenge = try await runtime.request("device_code_request")
                try Task.checkCancellation()
                guard attempt == generation else { return }
                guard let code = challenge["user_code"]?.string,
                      let raw = challenge["verification_url"]?.string,
                      let url = URL(string: raw), url.scheme == "https",
                      ["auth.openai.com", "chatgpt.com"].contains(url.host?.lowercased() ?? "") else {
                    throw RuntimeFailure(code: "AUTH_INVALID_CHALLENGE")
                }
                authorization = challenge
                update { $0.deviceCode = code; $0.verificationURL = url }
            } catch {
                guard attempt == generation, !isCancellation(error) else { return }
                let code = safeCode(error)
                update { $0.errorCode = code; $0.statusKey = MobileErrorMessage.key(for: code) }
            }
        }
    }

    func completeLogin() {
        guard !loginBusy, !signedIn, let url = verificationURL, !authorization.isEmpty else { return }
        let attempt = generation
        let challenge = authorization
        update { $0.loginBusy = true; $0.errorCode = nil; $0.statusKey = .confirmingLogin }
        let started = authBrowser.open(url) { [weak self] outcome in
            self?.browserFinished(outcome, attempt: attempt)
        }
        guard started else { finishFailure("AUTH_BROWSER_FAILED"); return }
        // A browser implementation may report failure synchronously from open().
        guard attempt == generation else { return }
        loginTask = Task { [weak self] in
            guard let self else { return }
            defer { finishTask(attempt: attempt) }
            do {
                let result = try await runtime.request("device_code_complete", challenge, timeout: 300)
                try Task.checkCancellation()
                guard attempt == generation else { return }
                let value = try decodeCredentials(result, previous: nil)
                try store.save(value)
                credentials = value
                confirmationTask?.cancel(); confirmationTask = nil
                authorization = [:]
                update {
                    $0.signedIn = true; $0.loginBusy = false
                    $0.deviceCode = nil; $0.verificationURL = nil
                    $0.statusKey = .ready
                }
                authBrowser.close()
            } catch {
                if attempt == generation { finishFailure(safeCode(error)) }
            }
        }
    }

    func cancelLogin() {
        invalidateAuthorization()
        update {
            $0.deviceCode = nil; $0.verificationURL = nil; $0.loginBusy = false
            if !$0.signedIn { $0.errorCode = nil; $0.statusKey = .signedOut }
        }
    }

    /// A failing Keychain deletion leaves the authenticated account intact.
    /// The session coordinator is responsible for stopping local work beforehand.
    func clear() throws {
        try store.clear()
        invalidateAuthorization()
        credentials = nil
        update { $0 = State() }
    }

    func freshCredentials() async throws -> ChatGPTCredentials {
        guard let existing = credentials else { throw RuntimeFailure(code: "AUTH_REQUIRED") }
        guard now().timeIntervalSince(existing.savedAt) > 900 else { return existing }
        let attempt = generation
        var previous: [String: JSONValue] = ["refresh_token": .string(existing.refreshToken), "account_id": .string(existing.accountID)]
        if let idToken = existing.idToken { previous["id_token"] = .string(idToken) }
        let refreshed = try await runtime.request("auth_refresh", previous)
        try Task.checkCancellation()
        guard attempt == generation, credentials != nil else { throw CancellationError() }
        let value = try decodeCredentials(refreshed, previous: existing)
        try store.save(value)
        credentials = value
        return value
    }

    private func browserFinished(_ outcome: MobileAuthBrowserOutcome, attempt: UInt64) {
        guard attempt == generation, loginBusy, !signedIn else { return }
        guard case .dismissed = outcome else { finishFailure("AUTH_BROWSER_FAILED"); return }
        // Dismissal is not an authorization result. Keep the original provider poll.
        update { $0.statusKey = .confirmingLogin }
        guard confirmationTask == nil else { return }
        confirmationTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await waitForAuthConfirmation()
                try Task.checkCancellation()
                guard attempt == generation, loginBusy, !signedIn else { return }
                finishFailure("AUTH_CONFIRMATION_TIMEOUT")
            } catch {
                // A completed or explicitly cancelled authorization ends the wait.
            }
        }
    }

    private func finishFailure(_ code: String) {
        invalidateAuthorization()
        update {
            $0.deviceCode = nil; $0.verificationURL = nil; $0.loginBusy = false
            $0.errorCode = code; $0.statusKey = .loginRetry
        }
    }

    private func invalidateAuthorization() {
        generation &+= 1
        loginTask?.cancel(); loginTask = nil
        confirmationTask?.cancel(); confirmationTask = nil
        authorization = [:]
        authBrowser.close()
    }

    private func finishTask(attempt: UInt64) {
        guard attempt == generation else { return }
        loginTask = nil
        update { $0.loginBusy = false }
    }

    private func decodeCredentials(_ result: [String: JSONValue], previous: ChatGPTCredentials?) throws -> ChatGPTCredentials {
        guard let access = result["access_token"]?.string, !access.isEmpty,
              let refresh = result["refresh_token"]?.string ?? previous?.refreshToken,
              let account = result["account_id"]?.string ?? previous?.accountID, !account.isEmpty else {
            throw RuntimeFailure(code: "AUTH_INVALID_TOKENS")
        }
        return ChatGPTCredentials(accessToken: access, refreshToken: refresh,
            idToken: result["id_token"]?.string ?? previous?.idToken,
            accountID: account, savedAt: now())
    }

    private func update(_ mutation: (inout State) -> Void) {
        let previous = state
        mutation(&state)
        if state != previous { onChange?(state) }
    }

    private func safeCode(_ error: Error) -> String {
        (error as? RuntimeFailure)?.code ?? "LIVE_OPERATION_FAILED"
    }

    private func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as? RuntimeFailure)?.code == "CANCELLED"
    }
}
