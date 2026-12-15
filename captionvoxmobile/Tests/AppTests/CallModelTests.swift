import XCTest
@testable import FielvioPhone

@MainActor
final class CallModelTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var contextsURL: URL!
    override func setUp() {
        suite = "call-model-tests-" + UUID().uuidString
        defaults = UserDefaults(suiteName: suite)
        contextsURL = FileManager.default.temporaryDirectory.appendingPathComponent(suite + ".json")
    }
    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: contextsURL)
    }

    private func make(storage: TestCallStorage = TestCallStorage(), bridge: TestCallBridge,
                      gateway: TestCallGateway) -> CallModel {
        let model = CallModel(storage: storage, defaults: defaults, contexts: CallContextStore(url: contextsURL), gatewayFactory: { gateway }, verify: { _ in })
        model.setSupportedLanguages(["en", "pl", "de", "fr", "es", "it"])
        model.startUnavailable = { nil }; model.makeBridge = { bridge }
        model.setDestination(number: "+48 600 123 456", displayName: "Saved person")
        return model
    }

    func testOwnNumberWarnsOnlyAfterAttemptAndNeverStartsAudioOrDials() async {
        defaults.set("+48600123456", forKey: "calling.devicePhoneNumber")
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.setDestination(number: "0048 (600) 123-456", displayName: nil)
        XCTAssertNil(model.errorKey)

        model.startCall()
        XCTAssertEqual(model.errorKey, .callsSameDeviceNotice)
        XCTAssertFalse(model.active)
        XCTAssertFalse(bridge.started)
        let avoidedDials = await gateway.dialCount
        XCTAssertEqual(avoidedDials, 0)

        model.setDestination(number: "+48 600 123 457", displayName: nil)
        XCTAssertNil(model.errorKey)
        if model.active {
            model.endCall()
            await wait { !model.active }
            return
        }
        model.startCall()
        await gateway.waitForConnection()
        let actualDials = await gateway.dialCount
        XCTAssertEqual(actualDials, 1)
        model.endCall()
        await wait { !model.active }
    }

    func testDevicePhoneNumberCanBeSavedChangedAndClearedLocally() {
        let model = make(bridge: TestCallBridge(), gateway: TestCallGateway())
        XCTAssertNil(model.devicePhoneNumber)
        model.setDevicePhoneNumber("0048 600 123 456")
        XCTAssertEqual(model.devicePhoneNumber, "+48600123456")
        model.setDevicePhoneNumber("600123457")
        XCTAssertEqual(model.devicePhoneNumber, "+48600123456")
        model.setDevicePhoneNumber("+48 600 123 457")

        let reopened = make(bridge: TestCallBridge(), gateway: TestCallGateway())
        XCTAssertEqual(reopened.devicePhoneNumber, "+48600123457")
        reopened.setDevicePhoneNumber(nil)
        let cleared = make(bridge: TestCallBridge(), gateway: TestCallGateway())
        XCTAssertNil(cleared.devicePhoneNumber)
    }

    func testStopDuringPreparationMutesImmediatelyAndNeverDials() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.holdPreparation = true
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall()
        await wait { bridge.started }
        model.endCall()
        XCTAssertTrue(bridge.muted)
        XCTAssertTrue(model.active, "Ending retains exclusivity until cleanup")
        XCTAssertEqual(model.phaseKey, .callsEnding)
        bridge.finishPreparation()
        await wait { !model.active }
        let dials = await gateway.dialCount
        XCTAssertEqual(dials, 0)
        XCTAssertTrue(bridge.stopped)
    }

    func testOnlyConnectedCallRoutesRemoteAudioAndLateEventsCannotReopenIt() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall()
        await gateway.waitForConnection()
        await gateway.emit(.audio(Data([0,1])))
        await Task.yield()
        XCTAssertTrue(bridge.received.isEmpty)
        await gateway.emit(.state(.connected))
        await wait { model.phaseKey == .callsConnected }
        await gateway.emit(.audio(Data([0,1])))
        await wait { bridge.received.count == 1 }
        model.toggleMute(); XCTAssertTrue(model.isMuted); XCTAssertTrue(bridge.userMuted)
        model.selectSourceLanguage("fr"); XCTAssertEqual(model.sourceLanguage, "en")
        model.endCall()
        await wait { !model.active }
        await gateway.emit(.state(.connected))
        await gateway.emit(.audio(Data([2,3])))
        await Task.yield()
        XCTAssertEqual(bridge.received.count, 1)
        XCTAssertFalse(model.active)
        XCTAssertEqual(model.phaseKey, .callsEnded)
    }

    func testContextIsExplicitForEachCallAndFrozenAtStart() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        let context = CallContext(name: "Shipping", notes: "Atlas is the product name.")
        XCTAssertTrue(model.contexts.save(context))
        XCTAssertNil(model.selectedContextID)
        model.selectContext(context.id)
        XCTAssertEqual(model.selectedContextID, context.id)
        model.startCall()
        var edited = context
        edited.notes = "New details for a future call."
        XCTAssertTrue(model.contexts.save(edited))
        model.selectContext(edited.id)
        await gateway.waitForConnection()
        XCTAssertEqual(bridge.context, context)
        XCTAssertNil(model.selectedContextID)
        model.endCall()
        await wait { !model.active }

        let next = TestCallBridge(), nextGateway = TestCallGateway()
        let reopened = make(bridge: next, gateway: nextGateway)
        XCTAssertEqual(reopened.contexts.context(with: context.id), edited)
        XCTAssertNil(reopened.selectedContextID)
        reopened.startCall()
        await nextGateway.waitForConnection()
        XCTAssertNil(next.context)
        reopened.endCall()
        await wait { !reopened.active }
    }

    func testCallVolumeRestoresAndUpdatesCurrentCallWithoutRedial() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        XCTAssertEqual(model.volume, CallVolume(lector: 0.85, original: 0.10))
        let before = CallVolume(lector: 0.60, original: 0)
        model.setVolume(before)
        model.startCall()
        await gateway.waitForConnection()
        await gateway.emit(.state(.connected))
        await wait { model.phaseKey == .callsConnected }
        XCTAssertEqual(bridge.volume, before)

        let during = CallVolume(lector: 0, original: 0.50)
        model.setVolume(during)
        XCTAssertEqual(bridge.volume, during)
        XCTAssertEqual(model.phaseKey, .callsConnected)
        let dials = await gateway.dialCount
        XCTAssertEqual(dials, 1)
        let restored = make(bridge: TestCallBridge(), gateway: TestCallGateway())
        XCTAssertEqual(restored.volume, during, "Zero is a saved setting")
        model.setVolume(.standard)
        XCTAssertEqual(bridge.volume, .standard)
        XCTAssertEqual(make(bridge: TestCallBridge(), gateway: TestCallGateway()).volume, .standard)
        model.endCall()
        await wait { !model.active }
    }

    func testGatewayFailureEndsBothDirectionsAndPreservesUserMessage() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.failure("DESTINATION_NOT_ALLOWED"))
        await wait { !model.active }
        XCTAssertEqual(model.errorKey, .callsDestinationBlocked)
        XCTAssertEqual(model.phaseKey, .callsFailed)
        XCTAssertTrue(bridge.muted && bridge.stopped)
        let stopped = await gateway.stopped
        XCTAssertTrue(stopped)
    }

    func testLiveFailureAfterAnswerKeepsTheCarrierCallOpen() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.state(.connected))
        await wait { model.phaseKey == .callsConnected }
        bridge.emitFailure("LIVE_SESSION_CLOSED")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(model.active)
        let stops = await gateway.stopCount
        XCTAssertEqual(stops, 0)
        XCTAssertEqual(model.translationStatus, .interrupted)
        XCTAssertEqual(model.phaseKey, .callsConnected)
        model.endCall()
        await wait { !model.active }
    }

    func testTranslationRecoveryStatusKeepsTheCallOpenAndIgnoresLateUpdatesAfterHangup() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.state(.connected))
        await wait { model.phaseKey == .callsConnected }

        bridge.emitTranslationStatus(.recovering)
        XCTAssertEqual(model.translationStatus, .recovering)
        bridge.emitTranslationStatus(.interrupted)
        XCTAssertEqual(model.translationStatus, .interrupted)
        model.retryTranslation()
        XCTAssertEqual(bridge.translationRetries, 1)
        bridge.emitTranslationStatus(.recovering)
        bridge.emitTranslationStatus(.ready)
        XCTAssertEqual(model.translationStatus, .ready)
        XCTAssertEqual(model.phaseKey, .callsConnected)
        let stopsBeforeHangup = await gateway.stopCount
        XCTAssertEqual(stopsBeforeHangup, 0)

        model.endCall()
        bridge.emitTranslationStatus(.recovering)
        XCTAssertEqual(model.translationStatus, .ready)
        await wait { !model.active }
        bridge.emitTranslationStatus(.interrupted)
        XCTAssertEqual(model.translationStatus, .ready)
    }

    func testRingbackStopsAtAnswerAndLateRingingCannotRestartIt() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.progress(.init(state: .ringing, recoverable: true)))
        await wait { bridge.ringing }
        await gateway.emit(.progress(.init(state: .preparing, answered: true, recoverable: true)))
        await wait { model.phaseKey == .callsConnectingAudio }
        XCTAssertFalse(bridge.ringing)
        XCTAssertFalse(bridge.connected)
        await gateway.emit(.state(.ringing))
        await gateway.emit(.progress(.init(state: .connected, answered: true, recoverable: true)))
        await wait { bridge.connected }
        XCTAssertFalse(bridge.ringing)
        await gateway.emit(.ended(.init(confirmed: true, reason: "REMOTE_END")))
        await wait { !model.active }
        XCTAssertEqual(model.phaseKey, .callsRemoteEnded)
        let stops = await gateway.stopCount
        XCTAssertEqual(stops, 0)
    }

    func testLateCarrierReceiptRemovesQuarantineWithoutSendingAnotherStop() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway(confirmation: false)
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.progress(.init(state: .connected, answered: true, recoverable: true)))
        await wait { model.phaseKey == .callsConnected }
        model.endCall()
        await wait { !model.active && model.blocksDialing }
        XCTAssertEqual(model.errorKey, .callsClosureUnconfirmed)
        await gateway.emit(.ended(.init(confirmed: true, reason: "LOCAL_END")))
        await wait { !model.blocksDialing }
        XCTAssertNil(model.errorKey)
        let stops = await gateway.stopCount
        XCTAssertEqual(stops, 1)
    }

    func testTransportLossAndRestorePauseMediaWithoutEndingOrRedialing() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        let connected = CallGatewayProgress(state: .connected, answered: true, recoverable: true)
        await gateway.emit(.progress(connected))
        await wait { bridge.connected }
        await gateway.emit(.reconnecting)
        await wait { model.phaseKey == .callsRecovering }
        XCTAssertTrue(model.active)
        XCTAssertFalse(bridge.connected)
        await gateway.emit(.progress(connected))
        await wait { bridge.connected }
        let dials = await gateway.dialCount, stops = await gateway.stopCount
        XCTAssertEqual(dials, 1)
        XCTAssertEqual(stops, 0)
        model.endCall()
        await wait { !model.active }
    }

    func testNewOriginCannotReuseExistingAccessCodeAndFailedSaveDoesNotMarkConfigured() async {
        let storage = TestCallStorage(), bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(storage: storage, bridge: bridge, gateway: gateway)
        model.configureService(url: "https://different.example.com", accessCode: "")
        XCTAssertEqual(model.errorKey, .callsConnectionFailed)
        XCTAssertEqual(storage.saveCount, 0)
        XCTAssertEqual(model.serviceURL, "https://calls.example.com")
        storage.failure = true
        model.configureService(url: "https://different.example.com", accessCode: "new-installation-token")
        await wait { !model.serviceBusy }
        XCTAssertEqual(model.serviceURL, "https://calls.example.com")
        XCTAssertEqual(model.errorKey, .callsConnectionFailed)
    }

    func testExpiredOpenAIAccountReturnsToDialerWithLoginMessageBeforeDialing() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.startFailure = "AUTH_REQUIRED"
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall()
        await wait { model.phaseKey == .callsFailed }
        XCTAssertFalse(model.active)
        XCTAssertEqual(model.errorKey, .sessionExpired)
        XCTAssertTrue(bridge.muted)
        let dials = await gateway.dialCount
        XCTAssertEqual(dials, 0)
    }

    func testNetworkLossUsesTheNetworkMessageAndStopsTheCall() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.failure("CALLS_CONNECTION_LOST"))
        await wait { !model.active }
        XCTAssertEqual(model.errorKey, .networkError)
        XCTAssertTrue(bridge.stopped)
        let stops = await gateway.stopCount
        XCTAssertEqual(stops, 1)
    }

    func testRenewalClearsOldCallErrorWhenReturningToOpenAILogin() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.startFailure = "AUTH_REQUIRED"
        let calls = make(bridge: bridge, gateway: gateway)
        let fixture = CallCompositionFixture(defaults: defaults, calls: calls)
        calls.makeBridge = { bridge }
        fixture.model.checkOnboarding()
        await wait { fixture.model.onboarding == .ready }
        calls.startCall()
        await wait { fixture.model.onboarding == .login && fixture.model.statusKey == .sessionExpired }
        XCTAssertFalse(fixture.model.signedIn)
        XCTAssertFalse(calls.active)
        XCTAssertEqual(fixture.model.statusKey, .sessionExpired)
        XCTAssertNil(calls.errorKey)
        XCTAssertEqual(fixture.credentials.clears, 1)
        let dials = await gateway.dialCount
        XCTAssertEqual(dials, 0)
    }

    func testCancelledTelnyxSetupDoesNotOverwriteANewerAttempt() async {
        let endpoint = URL(string: "https://calls.invalid")!
        var first: CheckedContinuation<[CallServiceConfiguration], Error>?
        var second: CheckedContinuation<[CallServiceConfiguration], Error>?
        var attempts = 0
        var firstFinished = false
        let calls = CallModel(storage: TestCallStorage(), defaults: defaults, telnyxEndpoint: endpoint,
                              authorizeTelnyx: { _ in
            attempts += 1
            let firstAttempt = attempts == 1
            defer { if firstAttempt { firstFinished = true } }
            return try await withCheckedThrowingContinuation { continuation in
                if firstAttempt { first = continuation } else { second = continuation }
            }
        })
        calls.connectTelnyx()
        await wait { first != nil }
        calls.cancelServiceSetup()
        XCTAssertFalse(calls.serviceBusy, "The screen must release immediately")

        calls.connectTelnyx()
        await wait { second != nil }
        first?.resume(throwing: RuntimeFailure(code: "CALLS_TELNYX_AUTH_TIMEOUT"))
        await wait { firstFinished }
        XCTAssertTrue(calls.serviceBusy, "An old attempt cannot release a newer one")
        XCTAssertNil(calls.telnyxError)
        second?.resume(returning: [])
        await wait { !calls.serviceBusy }
        XCTAssertEqual(calls.telnyxPhoneNumbers, [])
        XCTAssertNil(calls.telnyxError)
    }

    func testTelnyxTimeoutReleasesSetupAndExplainsTheNextStep() async {
        let calls = CallModel(storage: TestCallStorage(), defaults: defaults, telnyxEndpoint: URL(string: "https://calls.invalid"),
                              authorizeTelnyx: { _ in throw RuntimeFailure(code: "CALLS_TELNYX_AUTH_TIMEOUT") })
        calls.connectTelnyx()
        await wait { !calls.serviceBusy }
        XCTAssertEqual(calls.telnyxError, .callsTelnyxTimedOut)
        XCTAssertNil(calls.telnyxPhoneNumbers)
    }

    func testLanguagePairPersistsAndLiveSessionGuardPreventsCarrierRequest() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        let model = make(bridge: bridge, gateway: gateway)
        model.selectSourceLanguage("pl")
        XCTAssertEqual(model.targetLanguage, "en")
        model.selectTargetLanguage("it")
        let restored = make(bridge: TestCallBridge(), gateway: TestCallGateway())
        XCTAssertEqual(restored.sourceLanguage, "pl"); XCTAssertEqual(restored.targetLanguage, "it")
        model.startUnavailable = { .runtimeUnavailable }; model.startCall()
        XCTAssertFalse(model.active); XCTAssertFalse(bridge.started)
        XCTAssertEqual(model.errorKey, .runtimeUnavailable)
        let dials = await gateway.dialCount; XCTAssertEqual(dials, 0)
    }

    func testMissingModelReceiptDoesNotBlockSignOutWhenAudioAndCarrierAreClosed() async throws {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.closeFailure = "CLOSE_NOT_CONFIRMED"
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        try await model.finishForSignOut()
        XCTAssertFalse(model.blocksDialing)
        XCTAssertNil(model.errorKey)
        XCTAssertEqual(model.lastFailureCode, "CLOSE_NOT_CONFIRMED")
        let dials = await gateway.dialCount; XCTAssertEqual(dials, 1)
    }

    func testInterruptionWithIncompleteProviderReceiptReturnsToEditableDialerWithoutRedial() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.closeFailure = "CLOSE_INCOMPLETE"
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall()
        await gateway.waitForConnection()
        bridge.emitFailure("CALL_AUDIO_INTERRUPTED")
        await wait { model.phaseKey == .callsFailed }

        XCTAssertFalse(model.active)
        XCTAssertTrue(bridge.muted)
        XCTAssertEqual(model.lastFailureCode, "CLOSE_INCOMPLETE")
        XCTAssertFalse(model.blocksDialing)
        XCTAssertFalse(model.canRetryCallCleanup)
        model.setDestination(number: "+48 601 888 999", displayName: nil)
        XCTAssertEqual(model.phoneNumber, "+48 601 888 999")
        XCTAssertNil(model.errorKey)
        model.endCall()
        let dials = await gateway.dialCount, stops = await gateway.stopCount
        XCTAssertEqual(dials, 1)
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(bridge.stopCount, 1, "A terminal provider receipt is not retried")
    }

    func testLocalCleanupFailureRetainsExclusivityAndExplicitEndRetriesOnlyMissingCleanup() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.closeFailuresRemaining = 1; bridge.holdStop = true
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        await gateway.emit(.state(.connected))
        await wait { model.phaseKey == .callsConnected }

        model.endCall()
        await wait { bridge.stopPending }
        XCTAssertTrue(bridge.muted)
        XCTAssertTrue(model.active)
        model.endCall(); model.startCall()
        XCTAssertEqual(bridge.stopCount, 1, "Repeated End joins the pending attempt")
        bridge.finishStop()
        await wait { model.phaseKey == .callsFailed }
        XCTAssertFalse(model.active, "Retry happens from the dialer")
        XCTAssertTrue(model.blocksDialing)
        XCTAssertTrue(model.canRetryCallCleanup)
        XCTAssertTrue(bridge.muted)
        XCTAssertEqual(model.lastFailureCode, "CALL_AUDIO_STOP_FAILED")
        XCTAssertEqual(model.errorKey, .callsLocalAudioCleanup)
        model.startCall()
        await gateway.emit(.state(.connected))
        await gateway.emit(.audio(Data([2, 3])))
        bridge.emitFailure("OLD_FAILURE")
        await Task.yield()
        XCTAssertEqual(model.phaseKey, .callsFailed)
        XCTAssertEqual(model.lastFailureCode, "CALL_AUDIO_STOP_FAILED")
        XCTAssertTrue(bridge.received.isEmpty)
        XCTAssertEqual(bridge.stopCount, 1, "Old callbacks cannot retry local teardown")

        model.endCall()
        await wait { model.phaseKey == .callsEnded }
        XCTAssertEqual(bridge.stopCount, 2)
        XCTAssertFalse(model.blocksDialing)
        XCTAssertFalse(model.canRetryCallCleanup)
        XCTAssertNil(model.errorKey)
        XCTAssertNil(model.lastFailureCode)
        XCTAssertEqual(model.phaseKey, .callsEnded)
        let stops = await gateway.stopCount, dials = await gateway.dialCount
        XCTAssertEqual(stops, 1, "Confirmed carrier hangup is not repeated")
        XCTAssertEqual(dials, 1)
        model.endCall()
        XCTAssertEqual(bridge.stopCount, 2)
    }

    func testSignOutLocalCleanupFailureBlocksAnotherDialAndKeepsAccountUntilExplicitRetry() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway()
        bridge.closeFailuresRemaining = 1
        let calls = make(bridge: bridge, gateway: gateway)
        let fixture = CallCompositionFixture(defaults: defaults, calls: calls)
        fixture.model.calls.makeBridge = { bridge }
        fixture.model.checkOnboarding()
        await wait { fixture.model.onboarding == .ready }
        calls.startCall(); await gateway.waitForConnection()
        fixture.model.signOut()
        await wait { !fixture.model.signOutBusy }
        XCTAssertEqual(bridge.stopCount, 1, "One signout action must not retry failed teardown")
        XCTAssertFalse(calls.active)
        XCTAssertTrue(fixture.model.signedIn)
        XCTAssertEqual(fixture.credentials.clears, 0)
        XCTAssertEqual(fixture.model.errorCode, "CALL_AUDIO_STOP_FAILED")
        calls.startCall()

        fixture.model.signOut()
        await wait { !fixture.model.signOutBusy }
        XCTAssertFalse(fixture.model.signedIn)
        XCTAssertFalse(calls.active)
        XCTAssertEqual(fixture.credentials.clears, 1)
        XCTAssertEqual(bridge.stopCount, 2)
        XCTAssertNil(fixture.model.errorCode)
        let stops = await gateway.stopCount, dials = await gateway.dialCount
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(dials, 1)
    }

    func testOnboardingRequiresExplicitNumberChoiceAndConfirmedGatewayBeforeDialing() async throws {
        try await assertOnboardingVerifiesTheSelectedNumber(renewable: true)
    }

    func testLegacyTelnyxChoiceRequiresSelectionAndVerificationBeforeSaving() async throws {
        try await assertOnboardingVerifiesTheSelectedNumber(renewable: false)
    }

    private func assertOnboardingVerifiesTheSelectedNumber(renewable: Bool) async throws {
        let endpoint = URL(string: "https://calls.example.com")!
        let storage = TestCallStorage(config: nil), gateway = TestCallGateway()
        let number = "+48111222333"
        let pending = CallServiceConfiguration(baseURL: endpoint, accessCode: "fp2_test",
            fromNumber: number, selectionExpiresAt: Date().addingTimeInterval(200))
        let approved = CallServiceConfiguration(baseURL: endpoint, accessCode: renewable ? pending.accessCode : "cvx1.test",
            fromNumber: number, expiresAt: Date().addingTimeInterval(3_000))
        var confirmed = 0
        var verification: CheckedContinuation<Void, Error>?
        let calls = CallModel(storage: TestCallStorage(), defaults: defaults, gatewayFactory: { gateway },
            verify: { config in
                XCTAssertEqual(config.fromNumber, number)
                try await withCheckedThrowingContinuation { verification = $0 }
            }, telnyxEndpoint: endpoint, telnyxStorage: storage,
            authorizeTelnyx: { _ in [renewable ? pending : approved] },
            confirmTelnyx: { _ in confirmed += 1; return approved })
        let fixture = CallCompositionFixture(defaults: defaults, calls: calls)
        XCTAssertEqual(fixture.model.onboarding, .checking)
        fixture.model.checkOnboarding()
        await wait { fixture.model.onboarding == .connectTelnyx }
        calls.connectTelnyx()
        await wait { fixture.model.onboarding == .chooseNumber }
        XCTAssertEqual(confirmed, 0)
        XCTAssertNil(try storage.load())
        calls.selectTelnyxNumber(number)
        await wait { verification != nil }
        XCTAssertEqual(fixture.model.onboarding, .chooseNumber)
        XCTAssertTrue(calls.serviceBusy)
        XCTAssertNil(try storage.load())
        calls.startCall()
        let dials = await gateway.dialCount
        XCTAssertEqual(dials, 0)
        verification?.resume()
        await wait { fixture.model.onboarding == .ready }
        XCTAssertEqual(confirmed, renewable ? 1 : 0)
        XCTAssertEqual(try storage.load()?.fromNumber, number)
        XCTAssertEqual(try storage.load()?.isRenewable, renewable)
    }

    func testExpiredSavedTelnyxRenewsAndOfflineFailureRetainsConfigurationForRetry() async throws {
        let endpoint = URL(string: "https://calls.example.com")!, number = "+48111222333"
        let saved = CallServiceConfiguration(baseURL: endpoint, accessCode: "fp2_test",
            fromNumber: number, expiresAt: Date().addingTimeInterval(-30))
        let renewed = CallServiceConfiguration(baseURL: endpoint, accessCode: saved.accessCode,
            fromNumber: number, expiresAt: Date().addingTimeInterval(3_000))
        let storage = TestCallStorage(config: saved)
        var renewals = 0
        let calls = CallModel(defaults: defaults, verify: { config in
            XCTAssertEqual(config.expiresAt, renewed.expiresAt)
        }, telnyxEndpoint: endpoint, telnyxStorage: storage, renewTelnyx: { _ in
            renewals += 1
            if renewals == 1 { throw URLError(.notConnectedToInternet) }
            return renewed
        })
        let fixture = CallCompositionFixture(defaults: defaults, calls: calls)
        fixture.model.checkOnboarding()
        await wait { fixture.model.onboarding == .retry }
        XCTAssertEqual(calls.telnyxError, .networkError)
        XCTAssertEqual(try storage.load()?.expiresAt, saved.expiresAt)
        fixture.model.retryOnboarding()
        await wait { fixture.model.onboarding == .ready }
        XCTAssertEqual(renewals, 2)
        XCTAssertEqual(try storage.load()?.expiresAt, renewed.expiresAt)
    }

    func testForegroundVerificationKeepsDialerVisibleAndClosesItIfAccessIsRejected() async throws {
        let endpoint = URL(string: "https://calls.example.com")!, number = "+48111222333"
        let saved = CallServiceConfiguration(baseURL: endpoint, accessCode: "legacy_test",
            fromNumber: number, expiresAt: Date().addingTimeInterval(3_000))
        let storage = TestCallStorage(config: saved), gateway = TestCallGateway()
        var checks = 0
        var check: CheckedContinuation<Void, Error>?
        let calls = CallModel(defaults: defaults, gatewayFactory: { gateway }, verify: { _ in
            checks += 1
            if checks == 2 { try await withCheckedThrowingContinuation { check = $0 } }
        }, telnyxEndpoint: endpoint, telnyxStorage: storage)
        let fixture = CallCompositionFixture(defaults: defaults, calls: calls)
        fixture.model.checkOnboarding()
        await wait { fixture.model.onboarding == .ready && !calls.serviceBusy }

        fixture.model.checkOnboarding()
        await wait { check != nil }
        XCTAssertEqual(fixture.model.onboarding, .ready)
        XCTAssertTrue(calls.serviceBusy)
        calls.startCall()
        let dials = await gateway.dialCount
        XCTAssertEqual(dials, 0)

        check?.resume(throwing: RuntimeFailure(code: "CALLS_ACCESS_REJECTED"))
        await wait { fixture.model.onboarding == .connectTelnyx }
        XCTAssertFalse(calls.isConfigured)
    }

    func testCancellingNumberConfirmationRevokesAndNeverUnlocksCalling() async throws {
        let endpoint = URL(string: "https://calls.example.com")!, number = "+48111222333"
        let storage = TestCallStorage(config: nil)
        let pending = CallServiceConfiguration(baseURL: endpoint, accessCode: "fp2_test",
            fromNumber: number, selectionExpiresAt: Date().addingTimeInterval(200))
        let approved = CallServiceConfiguration(baseURL: endpoint, accessCode: pending.accessCode,
            fromNumber: number, expiresAt: Date().addingTimeInterval(3_000))
        var confirmation: CheckedContinuation<CallServiceConfiguration, Error>?
        var revocations = 0, checks = 0
        let calls = CallModel(defaults: defaults, verify: { _ in checks += 1 },
            telnyxEndpoint: endpoint, telnyxStorage: storage, authorizeTelnyx: { _ in [pending] },
            confirmTelnyx: { _ in try await withCheckedThrowingContinuation { confirmation = $0 } },
            revokeTelnyx: { _ in revocations += 1 })
        let fixture = CallCompositionFixture(defaults: defaults, calls: calls)
        fixture.model.checkOnboarding()
        await wait { fixture.model.onboarding == .connectTelnyx }
        calls.connectTelnyx()
        await wait { fixture.model.onboarding == .chooseNumber }
        calls.selectTelnyxNumber(number)
        await wait { confirmation != nil }
        calls.cancelServiceSetup()
        confirmation?.resume(returning: approved)
        await wait { revocations == 1 }
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(fixture.model.onboarding, .connectTelnyx)
        XCTAssertNil(try storage.load())
    }

    func testLocalCleanupRecoveryPreservesUnconfirmedCarrierQuarantine() async {
        let bridge = TestCallBridge(), gateway = TestCallGateway(confirmation: false)
        bridge.closeFailuresRemaining = 1
        let model = make(bridge: bridge, gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        do { try await model.finishForSignOut(); XCTFail("Incomplete cleanup") }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "CALL_AUDIO_STOP_FAILED") }
        XCTAssertFalse(model.active)
        do { try await model.finishForSignOut(); XCTFail("Carrier uncertainty must remain quarantined") }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "HANGUP_UNCONFIRMED") }
        XCTAssertFalse(model.active, "Local audio cleanup has been confirmed")
        XCTAssertEqual(model.errorKey, .callsClosureUnconfirmed)
        model.startCall()
        XCTAssertFalse(model.active)
        let stops = await gateway.stopCount, dials = await gateway.dialCount
        XCTAssertEqual(stops, 1)
        XCTAssertEqual(dials, 1)
        XCTAssertEqual(bridge.stopCount, 2)
    }

    func testUnconfirmedCarrierClosureBlocksSignOutAndAnotherDial() async {
        let gateway = TestCallGateway(confirmation: false)
        let model = make(bridge: TestCallBridge(), gateway: gateway)
        model.startCall(); await gateway.waitForConnection()
        do { try await model.finishForSignOut(); XCTFail("Unconfirmed carrier closure") }
        catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "HANGUP_UNCONFIRMED") }
        model.startCall(); XCTAssertFalse(model.active)
        XCTAssertEqual(model.errorKey, .callsClosureUnconfirmed)
        let dials = await gateway.dialCount; XCTAssertEqual(dials, 1)
    }

    func testStoppedTransportCannotOpenSocketForLateConnect() async {
        let transport = CallGatewayTransport()
        let confirmed = await transport.stop(); XCTAssertTrue(confirmed)
        let config = CallServiceConfiguration(baseURL: URL(string: "https://127.0.0.1:1")!, accessCode: "test-only")
        do {
            try await transport.connect(configuration: config, destination: "+48600123456", source: "pl", target: "en", onEvent: { _ in })
            XCTFail("Late connect must fail before network I/O")
        } catch { XCTAssertEqual((error as? RuntimeFailure)?.code, "CALLS_TRANSPORT_CLOSED") }
    }

    private func wait(_ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !predicate(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(predicate(), "State did not settle", file: file, line: line)
    }
}

private final class TestCallStorage: CallConfigurationStorage {
    var failure = false, saveCount = 0
    private var config: CallServiceConfiguration?
    init(config: CallServiceConfiguration? = .init(baseURL: URL(string: "https://calls.example.com")!,
                                                   accessCode: "test-only-installation-token")) { self.config = config }
    func load() throws -> CallServiceConfiguration? { config }
    func save(_ configuration: CallServiceConfiguration) throws {
        saveCount += 1
        if failure { throw RuntimeFailure(code: "TEST_STORAGE_FAILURE") }
        config = configuration
    }
    func clear() throws {
        if failure { throw RuntimeFailure(code: "TEST_STORAGE_FAILURE") }
        config = nil
    }
}

@MainActor
private final class TestCallBridge: CallTranslationHandling {
    var started = false, muted = false, userMuted = false, stopped = false, holdPreparation = false
    var ringing = false, connected = false
    var holdStop = false, closeFailuresRemaining = 0, stopCount = 0
    var received: [Data] = []
    var closeFailure: String?, startFailure: String?
    var volume: CallVolume = .standard
    var context: CallContext?
    var continuation: CheckedContinuation<Void, Never>?
    private var stopContinuation: CheckedContinuation<Void, Never>?
    private var failure: (@Sendable (String) -> Void)?
    private var translationStatus: (@MainActor (CallTranslationStatus) -> Void)?
    private(set) var translationRetries = 0
    var stopPending: Bool { stopContinuation != nil }
    func start(source: String, target: String, voice: String, context: CallContext?,
               onOutgoing: @escaping @Sendable (Data) -> Void, onFailure: @escaping @Sendable (String) -> Void) async throws {
        started = true
        self.context = context
        failure = onFailure
        if let startFailure { throw RuntimeFailure(code: startFailure) }
        if holdPreparation { await withCheckedContinuation { continuation = $0 } }
        try Task.checkCancellation()
    }
    func finishPreparation() { continuation?.resume(); continuation = nil }
    func setConnected(_ value: Bool) { connected = value }
    func setRinging(_ value: Bool) { ringing = value }
    func setTranslationStatusHandler(_ handler: @escaping @MainActor (CallTranslationStatus) -> Void) { translationStatus = handler }
    func emitTranslationStatus(_ status: CallTranslationStatus) { translationStatus?(status) }
    func retryTranslation() { translationRetries += 1 }
    func receiveRemotePCM(_ data: Data) { received.append(data) }
    func setMuted(_ value: Bool) { userMuted = value }
    func setVolume(_ value: CallVolume) { volume = value }
    func muteNow() { muted = true }
    func stop() async -> String? {
        stopCount += 1
        if holdStop { await withCheckedContinuation { stopContinuation = $0 } }
        if closeFailuresRemaining > 0 {
            closeFailuresRemaining -= 1
            return "CALL_AUDIO_STOP_FAILED"
        }
        stopped = true
        return closeFailure
    }
    func finishStop() { holdStop = false; stopContinuation?.resume(); stopContinuation = nil }
    func emitFailure(_ code: String) { failure?(code) }
}

private actor TestCallGateway: CallGateway {
    let confirmation: Bool
    init(confirmation: Bool = true) { self.confirmation = confirmation }
    var dialCount = 0, stopCount = 0, stopped = false
    private var callback: (@Sendable (CallGatewayMessage) -> Void)?
    func connect(configuration: CallServiceConfiguration, destination: String, source: String, target: String,
                 onEvent: @escaping @Sendable (CallGatewayMessage) -> Void) async throws {
        dialCount += 1; callback = onEvent
    }
    func sendMixedPCM(_ data: Data) async {}
    func stop() async -> Bool { stopCount += 1; stopped = true; return confirmation }
    func emit(_ message: CallGatewayMessage) { callback?(message) }
    func waitForConnection(file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while dialCount == 0, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertGreaterThan(dialCount, 0, "Carrier never started", file: file, line: line)
    }
}

/// Composes the production calling model with synthetic account and capability ports.
@MainActor
private final class CallCompositionFixture {
    let runtime = CallCompositionRuntime()
    let credentials = CallCompositionCredentials()
    let model: MobileModel

    init(defaults: UserDefaults, calls: CallModel) {
        let services = MobileServices(runtime: runtime, credentials: credentials, runtimeAvailable: true,
            mediaAvailable: true, resources: {
                (try MobileResources.read("languages", as: LanguageRegistry.self),
                 try MobileResources.read("prompts", as: PromptCatalog.self))
            })
        model = MobileModel(services: services, defaults: defaults, callModel: calls)
    }
}

private actor CallCompositionRuntime: MobileRuntime {
    nonisolated let events = AsyncStream<[String: JSONValue]> { _ in }
    func request(_ op: String, _ params: [String: JSONValue], timeout: UInt64) async throws -> [String: JSONValue] {
        if op == "capabilities" { return ["voices": .array([.string("sol")])] }
        throw RuntimeFailure(code: "UNEXPECTED_CALL_COMPOSITION_OPERATION")
    }
}

private final class CallCompositionCredentials: MobileCredentials {
    private var saved: ChatGPTCredentials? = ChatGPTCredentials(accessToken: "synthetic", refreshToken: "synthetic", idToken: nil, accountID: "synthetic", savedAt: Date())
    var clears = 0
    func load() throws -> ChatGPTCredentials? { saved }
    func save(_ credentials: ChatGPTCredentials) throws { saved = credentials }
    func clear() throws { clears += 1; saved = nil }
}
