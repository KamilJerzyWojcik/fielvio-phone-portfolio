import XCTest
@testable import FielvioPhone

/// Production authentication coordination with controlled provider/browser and storage.
/// All account values are synthetic; these tests never open a browser or Keychain.
@MainActor
final class MobileAuthenticationIntegrationTests: XCTestCase {
    private func settle(_ condition: @escaping () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Authentication did not reach the expected state")
    }

    private func prepare(_ fixture: AuthenticationFixture) async throws {
        fixture.auth.signIn()
        try await settle { await fixture.runtime.count("device_code_request") == 1 }
        await fixture.runtime.resolve("device_code_request", with: .success([
            "user_code": .string("SYNTHETIC-CODE"),
            "verification_url": .string("https://auth.openai.com/device")
        ]))
        try await settle { fixture.auth.deviceCode == "SYNTHETIC-CODE" && !fixture.auth.loginBusy }
        fixture.auth.completeLogin()
        try await settle { await fixture.runtime.count("device_code_complete") == 1 }
    }

    func testBrowserDismissalKeepsTheSamePollAndPublishesOnlyPersistedLogin() async throws {
        let fixture = AuthenticationFixture()
        var states: [MobileAuthentication.State] = []
        fixture.auth.onChange = { states.append($0) }
        try await prepare(fixture)
        fixture.browser.finish(.dismissed)
        XCTAssertTrue(fixture.auth.loginBusy)
        XCTAssertEqual(fixture.auth.statusKey, .confirmingLogin)
        XCTAssertFalse(fixture.auth.signedIn)
        await fixture.runtime.resolve("device_code_complete", with: .success(fixture.tokens))
        try await settle { fixture.auth.signedIn && !fixture.auth.loginBusy }
        let pollCount = await fixture.runtime.count("device_code_complete")
        XCTAssertEqual(pollCount, 1)
        XCTAssertEqual(fixture.store.saved?.accountID, "synthetic-account")
        XCTAssertEqual(fixture.auth.statusKey, .ready)
        XCTAssertNil(fixture.auth.deviceCode)
        XCTAssertNil(fixture.auth.verificationURL)
        XCTAssertTrue(states.contains { $0.signedIn && $0.deviceCode == nil })
        XCTAssertEqual(fixture.browser.openedURL?.absoluteString, "https://auth.openai.com/device")
        try fixture.auth.clear()
    }

    func testCredentialSaveFailureNeverPublishesAnAuthenticatedAccount() async throws {
        let fixture = AuthenticationFixture()
        fixture.store.saveFailure = "KEYCHAIN_WRITE_FAILED_TEST"
        try await prepare(fixture)
        await fixture.runtime.resolve("device_code_complete", with: .success(fixture.tokens))
        try await settle { !fixture.auth.loginBusy }
        XCTAssertFalse(fixture.auth.signedIn)
        XCTAssertNil(fixture.store.saved)
        XCTAssertEqual(fixture.auth.statusKey, .loginRetry)
        XCTAssertEqual(fixture.auth.errorCode, "KEYCHAIN_WRITE_FAILED_TEST")
        XCTAssertNil(fixture.auth.deviceCode)
        XCTAssertNil(fixture.auth.verificationURL)
    }

    func testCancelledPollAndOldBrowserCallbackCannotAuthenticateTheNextAttempt() async throws {
        let fixture = AuthenticationFixture()
        try await prepare(fixture)
        let oldCompletion = fixture.browser.completion
        fixture.auth.cancelLogin()
        fixture.auth.signIn()
        try await settle { await fixture.runtime.count("device_code_request") == 2 }
        oldCompletion?(.failed)
        await fixture.runtime.resolve("device_code_complete", with: .success(fixture.tokens))
        await fixture.runtime.resolve("device_code_request", with: .success([
            "user_code": .string("FRESH-CODE"),
            "verification_url": .string("https://chatgpt.com/device")
        ]))
        try await settle { fixture.auth.deviceCode == "FRESH-CODE" && !fixture.auth.loginBusy }
        XCTAssertFalse(fixture.auth.signedIn)
        XCTAssertNil(fixture.store.saved)
        XCTAssertNil(fixture.auth.errorCode)
        fixture.auth.cancelLogin()
    }

    func testFailedClearRetainsRestoredCredentialsAndRetrySignsOut() async throws {
        let fixture = AuthenticationFixture()
        fixture.store.saved = fixture.credentials
        try fixture.auth.restore()
        fixture.store.clearFailure = "KEYCHAIN_DELETE_FAILED_TEST"
        XCTAssertThrowsError(try fixture.auth.clear())
        XCTAssertTrue(fixture.auth.signedIn)
        let retained = try await fixture.auth.freshCredentials()
        XCTAssertEqual(retained.accountID, "synthetic-account")
        XCTAssertEqual(fixture.store.saved?.accessToken, "synthetic-access")
        fixture.store.clearFailure = nil
        try fixture.auth.clear()
        XCTAssertFalse(fixture.auth.signedIn)
        XCTAssertNil(fixture.store.saved)
        XCTAssertEqual(fixture.auth.statusKey, .signedOut)
        do {
            _ = try await fixture.auth.freshCredentials()
            XCTFail("Signed-out authentication returned credentials")
        } catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "AUTH_REQUIRED") }
    }

    func testRefreshPreservesOmittedFieldsAndPersistsUsingTheInjectedClock() async throws {
        let fixture = AuthenticationFixture()
        fixture.store.saved = fixture.credentials
        fixture.now = fixture.credentials.savedAt.addingTimeInterval(901)
        try fixture.auth.restore()
        let refresh = Task { try await fixture.auth.freshCredentials() }
        try await settle { await fixture.runtime.count("auth_refresh") == 1 }
        await fixture.runtime.resolve("auth_refresh", with: .success(["access_token": .string("synthetic-refreshed")]))
        let result = try await refresh.value
        XCTAssertEqual(result.accessToken, "synthetic-refreshed")
        XCTAssertEqual(result.refreshToken, "synthetic-refresh")
        XCTAssertEqual(result.accountID, "synthetic-account")
        XCTAssertEqual(result.idToken, "synthetic-id")
        XCTAssertEqual(result.savedAt, fixture.now)
        XCTAssertEqual(fixture.store.saved?.accessToken, result.accessToken)
        let request = await fixture.runtime.parameters(for: "auth_refresh")
        XCTAssertEqual(request?["refresh_token"]?.string, "synthetic-refresh")
        XCTAssertEqual(request?["account_id"]?.string, "synthetic-account")
        XCTAssertEqual(request?["id_token"]?.string, "synthetic-id")
        try fixture.auth.clear()
    }

    func testLateRefreshCannotRecreateCredentialsAfterCancellationOrSignOut() async throws {
        for clearAfterCancel in [false, true] {
            let fixture = AuthenticationFixture()
            fixture.store.saved = fixture.credentials
            fixture.now = fixture.credentials.savedAt.addingTimeInterval(901)
            try fixture.auth.restore()
            let refresh = Task { try await fixture.auth.freshCredentials() }
            try await settle { await fixture.runtime.count("auth_refresh") == 1 }
            if clearAfterCancel { try fixture.auth.clear() }
            else { fixture.auth.cancelLogin() }
            await fixture.runtime.resolve("auth_refresh", with: .success(["access_token": .string("stale-token")]))
            do { _ = try await refresh.value; XCTFail("Stale refresh must be rejected") }
            catch { XCTAssertTrue(error is CancellationError) }
            XCTAssertEqual(fixture.auth.signedIn, !clearAfterCancel)
            XCTAssertEqual(fixture.store.saved?.accessToken, clearAfterCancel ? nil : "synthetic-access")
            if !clearAfterCancel { try fixture.auth.clear() }
        }
    }
}

@MainActor
private final class AuthenticationFixture {
    let runtime = AuthenticationRuntime()
    let store = AuthenticationStore()
    let browser = AuthenticationBrowser()
    var now = Date(timeIntervalSinceReferenceDate: 800_000_000)
    lazy var auth = MobileAuthentication(runtime: runtime, credentials: store, authBrowser: browser,
        waitForAuthConfirmation: { try await Task.sleep(for: .seconds(3_600)) },
        runtimeAvailable: true, now: { [unowned self] in self.now })
    var credentials: ChatGPTCredentials {
        ChatGPTCredentials(accessToken: "synthetic-access", refreshToken: "synthetic-refresh",
            idToken: "synthetic-id", accountID: "synthetic-account",
            savedAt: Date(timeIntervalSinceReferenceDate: 800_000_000))
    }
    var tokens: [String: JSONValue] {
        ["access_token": .string("synthetic-access"), "refresh_token": .string("synthetic-refresh"),
         "id_token": .string("synthetic-id"), "account_id": .string("synthetic-account")]
    }
}

private actor AuthenticationRuntime: MobileRuntime {
    nonisolated let events = AsyncStream<[String: JSONValue]> { _ in }
    private var calls: [(String, [String: JSONValue])] = []
    private var pending: [String: [CheckedContinuation<[String: JSONValue], Error>]] = [:]
    func request(_ op: String, _ params: [String: JSONValue], timeout: UInt64) async throws -> [String: JSONValue] {
        calls.append((op, params))
        return try await withCheckedThrowingContinuation { pending[op, default: []].append($0) }
    }
    func count(_ op: String) -> Int { calls.filter { $0.0 == op }.count }
    func parameters(for op: String) -> [String: JSONValue]? { calls.last { $0.0 == op }?.1 }
    func resolve(_ op: String, with result: Result<[String: JSONValue], Error>) {
        guard var requests = pending[op], !requests.isEmpty else { return }
        let continuation = requests.removeFirst(); pending[op] = requests
        continuation.resume(with: result)
    }
}

private final class AuthenticationStore: MobileCredentials {
    var saved: ChatGPTCredentials?
    var saveFailure: String?
    var clearFailure: String?
    func load() throws -> ChatGPTCredentials? { saved }
    func save(_ credentials: ChatGPTCredentials) throws {
        if let saveFailure { throw RuntimeFailure(code: saveFailure) }
        saved = credentials
    }
    func clear() throws {
        if let clearFailure { throw RuntimeFailure(code: clearFailure) }
        saved = nil
    }
}

@MainActor
private final class AuthenticationBrowser: MobileAuthBrowser {
    var openedURL: URL?
    var completion: (@MainActor (MobileAuthBrowserOutcome) -> Void)?
    func open(_ url: URL, completion: @escaping @MainActor (MobileAuthBrowserOutcome) -> Void) -> Bool {
        openedURL = url; self.completion = completion; return true
    }
    func close() {}
    func finish(_ outcome: MobileAuthBrowserOutcome) { completion?(outcome) }
}
