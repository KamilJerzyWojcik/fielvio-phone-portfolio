import XCTest
import UIKit

final class TelnyxConnectionUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        if let app, app.state != .notRunning {
            if (testRun?.failureCount ?? 0) > 0 {
                add(XCTAttachment(screenshot: XCUIScreen.main.screenshot()))
                add(XCTAttachment(string: app.debugDescription))
            }
            app.terminate()
        }
        XCUIDevice.shared.orientation = .portrait
    }

    func testOnboardingWaitsForChatGPTAndConfirmedTelnyxNumber() {
        launchOnboarding(extra: ["--fixture-signed-out"])
        XCTAssertTrue(item("loginButton").waitForExistence(timeout: 5))
        XCTAssertFalse(item("calls.number").exists)
        item("loginButton").tap()
        let continueLogin = item("continueLoginButton")
        XCTAssertTrue(continueLogin.waitForExistence(timeout: 5))
        continueLogin.tap()

        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertEqual(connect.label, "Przejdź do Telnyx")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Allow (Zezwól)")).firstMatch.exists)
        XCTAssertFalse(item("calls.number").exists)
        XCTAssertFalse(item("phone.options").exists)
        attachScreenshot("Telnyx sign-in step")
        connect.tap()

        let number = item("calls.telnyx.number.+12025550110")
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        assertMinimumHitHeight(number)
        XCTAssertFalse(item("calls.telnyx.number.+12025550111").exists)
        XCTAssertFalse(item("calls.number").exists)
        attachScreenshot("Telnyx number step")
        number.tap()
        XCTAssertTrue(item("calls.number").waitForExistence(timeout: 5))
        XCTAssertTrue(item("phone.options").exists)
    }

    func testOnboardingCancellationKeepsDialerClosed() {
        launchOnboarding(extra: ["--fixture-telnyx-pending"])
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        let cancel = item("calls.connection.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertTrue(item("calls.connection.status").exists)
        cancel.tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertFalse(item("calls.number").exists)
    }

    func testOnboardingRetriesTheSameNumberAfterConfirmationFails() {
        launchOnboarding(extra: ["--fixture-telnyx-confirm-error"])
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        let number = item("calls.telnyx.number.+12025550110")
        XCTAssertTrue(number.waitForExistence(timeout: 5))
        number.tap()
        XCTAssertTrue(item("calls.telnyx.error").waitForExistence(timeout: 5))
        XCTAssertTrue(number.label.contains("Spróbuj ponownie"))
        XCTAssertFalse(item("calls.number").exists)
        number.tap()
        XCTAssertTrue(item("calls.number").waitForExistence(timeout: 5))
    }

    func testOnboardingAllowsChangingAccountBeforeNumberConfirmation() {
        launchOnboarding(language: "fr")
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        let back = item("onboarding.number.back")
        XCTAssertTrue(back.waitForExistence(timeout: 5))
        assertMinimumHitHeight(back)
        back.tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertEqual(connect.label, "Continuer vers Telnyx")
        XCTAssertFalse(item("calls.number").exists)
    }

    func testOnboardingKeepsDialerClosedWhenAccountHasNoAvailableNumber() {
        launchOnboarding(language: "es", extra: ["--fixture-telnyx-empty", "--fixture-dark"])
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        XCTAssertTrue(item("calls.telnyx.empty").waitForExistence(timeout: 5))
        XCTAssertEqual(connect.label, "Volver a conectar Telnyx")
        XCTAssertTrue(connect.isHittable)
        XCTAssertFalse(item("calls.number").exists)
    }

    func testOnboardingCheckingErrorOffersRetryOnCompactLandscape() {
        XCUIDevice.shared.orientation = .landscapeLeft
        launchOnboarding(language: "de", extra: ["--fixture-small", "--fixture-large", "--fixture-onboarding-check-error"])
        let retry = item("onboarding.check.retry")
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        XCTAssertEqual(retry.label, "Erneut versuchen")
        XCTAssertTrue(retry.isHittable)
        assertMinimumHitHeight(retry)
        XCTAssertFalse(item("calls.number").exists)
        retry.tap()
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertEqual(connect.label, "Weiter zu Telnyx")
        XCTAssertTrue(connect.isHittable)
        attachScreenshot("Telnyx sign-in in compact landscape at maximum text size")
    }

    private func attachScreenshot(_ name: String) {
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = name
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    private func launchOnboarding(language: String = "pl", extra: [String] = []) {
        app = XCUIApplication(bundleIdentifier: "pl.fielvio.phone.uihost")
        app.launchArguments = ["-AppleLanguages", "(pl)", "-AppleLocale", "pl_PL",
                               "--fixture-language", language, "--fixture-telnyx", "--fixture-onboarding"] + extra
        app.launch()
    }

    func testConnectChooseOutgoingNumberAndDisconnect() {
        launch(language: "pl", dark: true)
        let primary = item("calls.dial")
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertEqual(primary.label, "Połącz z Telnyx")
        primary.tap()

        let connect = item("calls.telnyx.connect")
        let secondNumber = item("calls.telnyx.number.+12025550111")
        XCTAssertTrue(secondNumber.waitForExistence(timeout: 5))
        XCTAssertTrue(secondNumber.label.contains("+12025550111"))
        secondNumber.tap()

        let outgoing = item("calls.telnyx.outgoing")
        XCTAssertTrue(outgoing.waitForExistence(timeout: 5))
        XCTAssertTrue(outgoing.label.contains("+12025550111") || (outgoing.value as? String)?.contains("+12025550111") == true)
        XCTAssertFalse(app.scrollViews.containing(.any, identifier: "calls.telnyx.outgoing").firstMatch.exists)
        XCTAssertFalse(app.collectionViews.containing(.any, identifier: "calls.telnyx.outgoing").firstMatch.exists)
        let done = item("calls.connection.done")
        XCTAssertTrue(done.isHittable)
        XCTAssertEqual(done.label, "Gotowe")
        assertMinimumHitHeight(done)
        XCTAssertGreaterThanOrEqual(done.frame.width, 44)
        let disconnectControl = item("calls.telnyx.disconnect")
        let before = [done.frame, outgoing.frame, disconnectControl.frame]
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.79))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
        start.press(forDuration: 0.01, thenDragTo: end)
        XCTAssertEqual([done.frame, outgoing.frame, disconnectControl.frame], before)
        end.press(forDuration: 0.01, thenDragTo: start)
        XCTAssertEqual([done.frame, outgoing.frame, disconnectControl.frame], before)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Telnyx connected with Polish Done"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        done.tap()
        XCTAssertTrue(primary.waitForExistence(timeout: 5))
        XCTAssertEqual(primary.label, "Zadzwoń")
        XCTAssertTrue(primary.isEnabled)

        item("phone.options").tap()
        item("calls.connection").tap()
        let disconnect = item("calls.telnyx.disconnect")
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5))
        XCTAssertEqual(disconnect.label, "Odłącz Telnyx")
        disconnect.tap()
        let confirmation = app.alerts.buttons["Odłącz Telnyx"].firstMatch
        if confirmation.exists { confirmation.tap() }
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertFalse(outgoing.exists)
    }

    func testTelnyxConnectionErrorKeepsRetryAvailable() {
        launch(language: "fr", fixture: "--fixture-telnyx-error")
        item("phone.options").tap()
        item("calls.connection").tap()
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        XCTAssertEqual(connect.label, "Connecter Telnyx")
        connect.tap()

        let error = item("calls.telnyx.error")
        XCTAssertTrue(error.waitForExistence(timeout: 5))
        XCTAssertEqual(error.label, "Impossible de se connecter à Telnyx. Réessayez.")
        XCTAssertTrue(connect.isEnabled)
        XCTAssertFalse(item("calls.telnyx.outgoing").exists)
    }

    func testCancellingPendingTelnyxSetupReleasesBothScreens() {
        launch(language: "pl", fixture: "--fixture-telnyx-pending")
        item("calls.dial").tap()
        let cancel = item("calls.connection.cancel")
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        XCTAssertEqual(cancel.label, "Anuluj")
        assertMinimumHitHeight(cancel)
        cancel.tap()

        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        item("calls.connection.done").tap()
        let dial = item("calls.dial")
        XCTAssertTrue(dial.waitForExistence(timeout: 5))
        XCTAssertTrue(dial.isEnabled)
    }

    func testNoNumbersExplainsWhyThereIsNothingToSelect() {
        launch(language: "en", fixture: "--fixture-telnyx-empty")
        item("phone.options").tap()
        item("calls.connection").tap()
        let connect = item("calls.telnyx.connect")
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()

        let empty = item("calls.telnyx.empty")
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertEqual(empty.label, "No numbers available for outgoing calls.")
        XCTAssertFalse(item("calls.telnyx.outgoing").exists)
    }

    private func launch(language: String, fixture: String? = nil, dark: Bool = false) {
        app = XCUIApplication(bundleIdentifier: "pl.fielvio.phone.uihost")
        app.launchArguments = ["-AppleLanguages", "(pl)", "-AppleLocale", "pl_PL", "--fixture-language", language, "--fixture-telnyx"]
        if let fixture { app.launchArguments.append(fixture) }
        if dark { app.launchArguments.append("--fixture-dark") }
        app.launch()
        XCTAssertTrue(item("calls.number").waitForExistence(timeout: 5))
    }

    private func item(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }
}
