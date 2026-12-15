import XCTest
import UIKit

final class CallingUITests: XCTestCase {
    private var app: XCUIApplication!
    override func setUp() { continueAfterFailure = false; XCUIDevice.shared.orientation = .portrait }
    override func tearDown() {
        if let app, app.state != .notRunning {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); image.lifetime = .keepAlways; add(image)
            if (testRun?.failureCount ?? 0) > 0 { add(XCTAttachment(string: app.debugDescription)) }
            app.terminate()
        }
        XCUIDevice.shared.orientation = .portrait
    }
    private func item(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: id).firstMatch }
    private func launch(language: String = "en", systemLanguage: String = "pl", extra: [String] = []) {
        app = XCUIApplication(bundleIdentifier: "pl.fielvio.phone.uihost")
        app.launchArguments = ["-AppleLanguages", "(\(systemLanguage))", "-AppleLocale", "pl_PL", "--fixture-language", language] + extra
        app.launch()
        let firstControl = extra.contains("--fixture-calls-active") ? "calls.activeContact" : "calls.number"
        XCTAssertTrue(item(firstControl).waitForExistence(timeout: 5))
    }

    func testUnconfirmedHangUpShowsOnlyTheRelevantFailure() {
        let configurations: [(String, String, String, UIDeviceOrientation, [String])] = [
            ("pl", "To numer tego iPhone’a. Wybierz inny numer, aby rozpocząć rozmowę.",
             "Zakończenie rozmowy nie jest potwierdzone.", .portrait, []),
            ("de", "Das ist die Nummer dieses iPhones. Wähle eine andere Nummer, um anzurufen.",
             "Das Anrufende ist nicht bestätigt.",
             .landscapeLeft, ["--fixture-large", "--fixture-dark"])
        ]
        for (language, message, closureMessage, orientation, extra) in configurations {
            XCUIDevice.shared.orientation = orientation
            launch(language: language, extra: ["--fixture-calls-active", "--fixture-calls-unconfirmed"] + extra)
            app.buttons["calls.hangUp"].tap()
            XCTAssertTrue(item("calls.number").waitForExistence(timeout: 5))
            XCTAssertFalse(item("calls.dial").isEnabled)
            XCTAssertFalse(item("calls.hangUp").exists)
            if orientation == .portrait {
                XCTAssertFalse(item("calls.sameDeviceNotice").exists)
                XCTAssertTrue(item("calls.error").label.contains(closureMessage))
            } else {
                reachable("calls.notice.open")
                item("calls.notice.open").tap()
                XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 3))
                let unrelatedNotice = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", message)).firstMatch
                XCTAssertFalse(unrelatedNotice.exists)
                XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", closureMessage)).firstMatch.exists)
            }
            app.terminate()
        }
    }

    func testTranslationCanBeResumedWithoutLeavingTheCall() {
        XCUIDevice.shared.orientation = .landscapeLeft
        launch(language: "pl", extra: ["--fixture-calls-active", "--fixture-translation-interrupted", "--fixture-large"])
        let interruption = item("calls.interruption")
        XCTAssertTrue(interruption.waitForExistence(timeout: 3))
        XCTAssertEqual(interruption.label, "Tłumaczenie przerwane")
        reachable("calls.hangUp")
        reachable("calls.retryInterruption")
        item("calls.retryInterruption").tap()
        XCTAssertTrue(interruption.waitForNonExistence(timeout: 3))
        XCTAssertTrue(item("calls.hangUp").isHittable)
    }

    func testTranslationRecoveryShowsProgressWithoutOfferingRetry() {
        let configurations: [(String, String, String, UIDeviceOrientation, [String])] = [
            ("pl", "en", "Odzyskiwanie tłumaczenia", .portrait, []),
            ("fr", "pl", "Rétablissement de la traduction", .landscapeLeft, ["--fixture-large", "--fixture-dark"])
        ]
        for (language, systemLanguage, status, orientation, extra) in configurations {
            XCUIDevice.shared.orientation = orientation
            launch(language: language, systemLanguage: systemLanguage,
                   extra: ["--fixture-calls-active", "--fixture-translation-recovering"] + extra)
            let progress = item("calls.translationRecovery")
            XCTAssertTrue(progress.waitForExistence(timeout: 3))
            XCTAssertEqual(progress.label, status)
            XCTAssertTrue(UITestGeometry.contains(progress.frame, in: app.frame))
            XCTAssertFalse(item("calls.interruption").exists)
            XCTAssertFalse(item("calls.retryInterruption").exists)
            reachable("calls.mute")
            reachable("calls.hangUp")
            item("calls.hangUp").tap()
            XCTAssertTrue(item("calls.number").waitForExistence(timeout: 3))
            XCTAssertFalse(progress.exists)
            app.terminate()
        }
    }

    func testThisIPhoneWarningAppearsOnlyAfterConfirmingAMatchingCall() {
        launch(language: "pl", extra: ["--fixture-calls-configured", "--fixture-paste-phone", "0048 600-123-456"])
        item("phone.options").tap()
        let settings = item("calls.deviceNumber.settings")
        reachable("calls.deviceNumber.settings")
        XCTAssertTrue(settings.label.contains("Numer tego iPhone’a"))
        settings.tap()
        let deviceNumber = item("calls.deviceNumber.input")
        let save = item("calls.deviceNumber.save")
        XCTAssertTrue(deviceNumber.waitForExistence(timeout: 3))
        deviceNumber.tap()
        deviceNumber.typeText("600")
        XCTAssertFalse(save.isEnabled)
        item("calls.deviceNumber.input.paste").tap()
        waitForValue(deviceNumber, "+48600123456")
        finishEditingPhone("calls.deviceNumber.input")
        save.tap()
        XCTAssertTrue(deviceNumber.waitForNonExistence(timeout: 3))
        XCTAssertTrue(settings.label.contains("+48600123456"))
        app.navigationBars.buttons.firstMatch.tap()

        let warning = "To numer tego iPhone’a. Wybierz inny numer, aby rozpocząć rozmowę."
        let disclosure = app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", warning)).firstMatch
        XCTAssertFalse(item("calls.error").exists)
        XCTAssertFalse(item("calls.sameDeviceNotice").exists)
        item("calls.dial").tap()
        let confirm = app.alerts.buttons["Zadzwoń"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        XCTAssertFalse(disclosure.exists)
        confirm.tap()
        let error = item("calls.error")
        XCTAssertTrue(error.waitForExistence(timeout: 3))
        XCTAssertEqual(error.label, warning)
        XCTAssertTrue(UITestGeometry.contains(error.frame, in: app.frame))
        XCTAssertFalse(item("calls.hangUp").exists)

        let destination = item("calls.number")
        destination.tap()
        destination.typeText("7")
        finishEditingPhone("calls.number")
        XCTAssertFalse(error.exists)
        item("calls.dial").tap()
        XCTAssertTrue(confirm.waitForExistence(timeout: 3))
        confirm.tap()
        XCTAssertTrue(item("calls.hangUp").waitForExistence(timeout: 3))
    }

    func testExpiredOpenAIAccessLeadsBackToLogin() {
        launch(language: "pl", extra: ["--fixture-calls-configured", "--fixture-call-failure", "AUTH_REQUIRED"])
        let recovery = item("calls.recover")
        XCTAssertEqual(recovery.label, "Zaloguj ponownie do OpenAI")
        reachable("calls.recover")
        recovery.tap()
        XCTAssertTrue(item("loginButton").waitForExistence(timeout: 5))
        XCTAssertFalse(item("calls.hangUp").exists)
    }

    func testRejectedCallingAccessOpensTelnyxSetupWithoutDiscardingNumber() {
        launch(language: "fr", extra: ["--fixture-calls-configured", "--fixture-telnyx",
                                       "--fixture-call-failure", "UNAUTHORIZED"])
        let recovery = item("calls.recover")
        XCTAssertTrue(recovery.waitForExistence(timeout: 5))
        recovery.tap()
        let outgoing = item("calls.telnyx.outgoing")
        XCTAssertTrue(outgoing.waitForExistence(timeout: 5))
        XCTAssertTrue(outgoing.label.contains("+12025550110"))
        let connect = item("calls.telnyx.connect")
        XCTAssertEqual(connect.label, "Connecter Telnyx")
        connect.tap()
        let replacement = item("calls.telnyx.number.+12025550111")
        XCTAssertTrue(replacement.waitForExistence(timeout: 5))
        replacement.tap()
        item("calls.connection.done").tap()
        XCTAssertTrue(item("calls.dial").waitForExistence(timeout: 5))
        XCTAssertFalse(recovery.exists)
    }

    func testMicrophoneRecoveryOpensAppSettings() {
        XCUIDevice.shared.orientation = .landscapeLeft
        launch(language: "en", extra: ["--fixture-calls-configured", "--fixture-large", "--fixture-dark",
                                       "--fixture-call-failure", "CALL_MICROPHONE_PERMISSION_DENIED"])
        let recovery = item("calls.recover")
        XCTAssertEqual(recovery.label, "Open microphone settings")
        reachable("calls.recover")
        recovery.tap()
        XCTAssertTrue(app.alerts.staticTexts["Opened URL"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label BEGINSWITH %@", "app-settings:")).firstMatch.exists)
    }

    func testCallVolumeIsAvailableBeforeAndDuringCallAndCanReset() {
        let cases = [
            ("en", "Call volume", "Voice", "Original", "Applies to both sides. The original gets quieter while the voice speaks.", false),
            ("pl", "Głośność rozmowy", "Lektor", "Oryginał", "Dla obu stron rozmowy. Oryginał cichnie, gdy mówi lektor.", true)
        ]
        for (language, title, lector, original, scope, active) in cases {
            XCUIDevice.shared.orientation = .portrait
            launch(language: language, extra: active ? ["--fixture-calls-active", "--fixture-large", "--fixture-dark"] : ["--fixture-calls-configured"])
            if active { XCUIDevice.shared.orientation = .landscapeLeft }
            let open = item("calls.volume.open")
            XCTAssertTrue(open.waitForExistence(timeout: 3))
            XCTAssertEqual(open.label, title)
            open.tap()
            XCTAssertTrue(app.staticTexts[scope].waitForExistence(timeout: 3))
            let voice = app.sliders["calls.volume.lector"], source = app.sliders["calls.volume.original"]
            func percentage(_ slider: XCUIElement) -> String? {
                (slider.value as? String)?.filter { !$0.isWhitespace }
            }
            XCTAssertEqual(voice.label, lector)
            XCTAssertEqual(source.label, original)
            XCTAssertEqual(percentage(voice), "85%")
            XCTAssertEqual(percentage(source), "10%")
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = "Call volume \(language)"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            reachable("calls.volume.lector")
            voice.adjust(toNormalizedSliderPosition: 0)
            XCTAssertEqual(percentage(voice), "0%")
            XCTAssertEqual(percentage(source), "10%")
            reachable("calls.volume.original")
            source.adjust(toNormalizedSliderPosition: 1)
            XCTAssertEqual(percentage(source), "100%")
            item("calls.volume.done").tap()
            open.tap()
            XCTAssertTrue(voice.waitForExistence(timeout: 3))
            XCTAssertEqual(percentage(voice), "0%")
            XCTAssertEqual(percentage(source), "100%")
            reachable("calls.volume.reset")
            item("calls.volume.reset").tap()
            XCTAssertEqual(percentage(voice), "85%")
            XCTAssertEqual(percentage(source), "10%")
            item("calls.volume.done").tap()
            XCTAssertTrue(item(active ? "calls.hangUp" : "calls.dial").isHittable)
            app.terminate()
        }
    }
    private func reachable(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let element = item(id)
        if !element.exists { XCTAssertTrue(element.waitForExistence(timeout: 5), id, file: file, line: line) }
        func fullyReachable() -> Bool {
            guard element.exists, element.isHittable, UITestGeometry.contains(element.frame, in: app.frame) else { return false }
            guard id == "calls.context" else { return true }
            return element.frame.minY >= app.navigationBars.firstMatch.frame.maxY
                && element.frame.maxY <= item("calls.dial").frame.minY
        }
        for _ in 0..<5 {
            if fullyReachable() { break }
            // Forms expose CollectionView; keyboard and background scroll views are not ancestors.
            let containers = app.collectionViews.containing(.any, identifier: id).allElementsBoundByIndex
                + app.scrollViews.containing(.any, identifier: id).allElementsBoundByIndex
            let scroller = containers.filter { $0.isHittable }.min {
                $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height
            }
            guard let scroller else { break }
            if id == "calls.context" {
                let viewport = scroller.frame
                let top = max(viewport.minY, app.navigationBars.firstMatch.frame.maxY)
                let bottom = min(viewport.maxY, item("calls.dial").frame.minY)
                let available = bottom - top
                let offset = (top + bottom) / 2 - element.frame.midY
                let distance = min(max(offset, -available * 0.7), available * 0.7)
                let origin = distance > 0 ? top + 10 : bottom - 10
                let start = scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: (origin - viewport.minY) / viewport.height))
                let end = start.withOffset(CGVector(dx: 0, dy: distance))
                start.press(forDuration: 0.01, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
            } else {
                let scrollTowardTop = element.frame.midY < scroller.frame.midY
                let start = scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollTowardTop ? 0.45 : 0.75))
                let end = scroller.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: scrollTowardTop ? 0.75 : 0.45))
                start.press(forDuration: 0.01, thenDragTo: end)
            }
        }
        if !fullyReachable() {
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in fullyReachable() }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed, "Unreachable \(id)", file: file, line: line)
        }
        XCTAssertTrue(element.isHittable, "Unreachable \(id)", file: file, line: line)
        XCTAssertTrue(UITestGeometry.contains(element.frame, in: app.frame), "Clipped \(id)", file: file, line: line)
        assertMinimumHitHeight(element, message: "Small hit target \(id)", file: file, line: line)
    }

    func testCallingCopyAndActionsInSixLanguagesOrientationsAndTextSizes() {
        let translations = [
            ("en", "Call", "My language", "Their language"),
            ("pl", "Zadzwoń", "Mój język", "Język rozmówcy"),
            ("de", "Anrufen", "Meine Sprache", "Sprache des Gegenübers"),
            ("fr", "Appeler", "Ma langue", "Langue de l’interlocuteur"),
            ("es", "Llamar", "Mi idioma", "Idioma del interlocutor"),
            ("it", "Chiama", "La mia lingua", "Lingua dell’interlocutore")
        ]
        for (language, dial, source, target) in translations {
            for large in [false, true] {
                launch(language: language, extra: ["--fixture-calls-configured", "--fixture-small"] + (large ? ["--fixture-large", "--fixture-dark"] : []))
                for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft] {
                    XCUIDevice.shared.orientation = orientation
                    reachable("calls.dial")
                    XCTAssertEqual(item("calls.dial").label, dial)
                    reachable("calls.source"); XCTAssertTrue(item("calls.source").label.contains(source))
                    reachable("calls.target"); XCTAssertTrue(item("calls.target").label.contains(target))
                    XCTAssertTrue(item("calls.source").label.contains("English"))
                    XCTAssertTrue(item("calls.target").label.contains("Polski"))
                    let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                    image.name = "calls-\(language)-\(large)-\(orientation.rawValue)"; image.lifetime = .keepAlways; add(image)
                }
                app.terminate()
            }
        }
    }

    func testProductPrivacyWebsiteOpensTheSelectedLanguage() {
        launch(language: "pl")
        item("phone.options").tap()
        item("phone.privacy").tap()
        let website = item("privacyWebsiteLink")
        for _ in 0..<20 {
            if website.isHittable { break }
            item("privacyPolicyDocument").swipeUp()
        }
        XCTAssertTrue(website.exists)
        website.tap()
        XCTAssertTrue(app.alerts.staticTexts["https://fielviophone.fielvio.pl/pl/privacy/"].waitForExistence(timeout: 5))
    }

    func testPhoneOpensTheDialerAndSettingsBannerLinksToFielvio() {
        launch(language: "pl")
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertTrue(item("calls.number").isHittable)
        item("phone.options").tap()
        let banner = item("fielvio.contact")
        XCTAssertTrue(banner.waitForExistence(timeout: 5))
        XCTAssertTrue(banner.isHittable)
        banner.tap()
        XCTAssertTrue(app.alerts.staticTexts["https://fielvio.pl/"].waitForExistence(timeout: 5))
    }

    func testStandardLandscapeShowsTheWholeDestinationAndLanguagePair() {
        for language in ["en", "pl", "de", "fr", "es", "it"] {
            launch(language: language, extra: ["--fixture-calls-configured", "--fixture-small", "--fixture-calls-contact"])
            XCUIDevice.shared.orientation = .landscapeLeft
            let dial = item("calls.dial")
            let settled = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                self.app.frame.width > self.app.frame.height && dial.isHittable
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 5), .completed)
            for id in ["calls.number", "calls.source", "calls.target"] {
                let value = item(id)
                XCTAssertTrue(value.isHittable, id)
                XCTAssertGreaterThanOrEqual(value.frame.minY, app.navigationBars.firstMatch.frame.maxY, id)
                XCTAssertLessThanOrEqual(value.frame.maxY, dial.frame.minY - 8, "Covered by Call: \(id)")
            }
            XCTAssertEqual(item("calls.number").value as? String, "+48600123456")
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = "calls-landscape-complete-\(language)"; image.lifetime = .keepAlways; add(image)
            app.terminate()
        }
    }

    func testCallSetupRemainsFixedWhenSwipedInBothOrientations() {
        launch(language: "pl", extra: ["--fixture-calls-configured", "--fixture-small"])
        let controls = ["calls.contacts", "calls.number", "calls.source", "calls.target", "calls.context", "calls.dial"]
        for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft] {
            XCUIDevice.shared.orientation = orientation
            let rotated = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                (self.app.frame.width > self.app.frame.height) == (orientation == .landscapeLeft)
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [rotated], timeout: 5), .completed)
            XCTAssertFalse(app.scrollViews.containing(.any, identifier: "calls.number").firstMatch.exists)
            let before = visibleFrames(controls)
            let contentTop = app.navigationBars.firstMatch.frame.maxY
            let contentBottom = item("calls.dial").frame.minY
            let content = CGRect(x: app.frame.minX, y: contentTop, width: app.frame.width,
                                 height: contentBottom - contentTop)
            for id in controls.dropLast() {
                XCTAssertTrue(UITestGeometry.contains(item(id).frame, in: content), "Outside call setup: \(id)")
            }
            swipeUp(in: content)
            XCTAssertEqual(visibleFrames(controls), before)
            capture("Fixed call setup in \(orientation == .portrait ? "portrait" : "landscape")")
        }
    }

    func testOnlyContactResultsScrollAndEmptyContactsStayFixed() {
        launch(extra: ["--fixture-calls-configured", "--fixture-many-contacts"])
        item("calls.contacts").tap()
        let header = ["calls.contacts.done", "calls.contacts.add", "calls.contacts.search"]
        XCTAssertTrue(item(header[0]).waitForExistence(timeout: 3))
        let before = visibleFrames(header)
        let firstRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Contact 10")).firstMatch
        XCTAssertTrue(firstRow.isHittable)
        let firstRowFrame = firstRow.frame
        let results = CGRect(x: firstRowFrame.minX, y: firstRowFrame.minY, width: firstRowFrame.width,
                             height: app.frame.maxY - firstRowFrame.minY)
        swipeUp(in: results)
        XCTAssertEqual(visibleFrames(header), before)
        XCTAssertTrue(!firstRow.isHittable || firstRow.frame.minY < firstRowFrame.minY - 20)
        let laterRows = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Contact 2"))
        for _ in 0..<5 where !laterRows.allElementsBoundByIndex.contains(where: \.isHittable) {
            swipeUp(in: results)
        }
        XCTAssertTrue(laterRows.allElementsBoundByIndex.contains(where: \.isHittable))
        XCTAssertEqual(visibleFrames(header), before)
        capture("Contact results scrolled under fixed controls")
        app.terminate()

        launch(extra: ["--fixture-calls-configured"])
        item("calls.contacts").tap()
        let emptyControls = ["calls.contacts.done", "calls.contacts.add", "calls.contacts.empty"]
        XCTAssertTrue(item(emptyControls[2]).waitForExistence(timeout: 3))
        XCTAssertFalse(app.scrollViews.containing(.any, identifier: "calls.contacts.empty").firstMatch.exists)
        let emptyFrames = visibleFrames(emptyControls)
        let emptyArea = app.frame.insetBy(dx: 20, dy: 100)
        swipe(in: emptyArea, upwards: true)
        XCTAssertEqual(visibleFrames(emptyControls), emptyFrames)
        swipe(in: emptyArea, upwards: false)
        XCTAssertEqual(visibleFrames(emptyControls), emptyFrames)
        XCTAssertFalse(item("calls.contacts.search").exists)
        capture("Fixed empty contacts")
    }

    private func visibleFrames(_ ids: [String]) -> [CGRect] {
        ids.map { id in
            let control = item(id)
            XCTAssertTrue(control.isHittable, "Unreachable without scrolling: \(id)")
            return control.frame
        }
    }

    private func swipeUp(in frame: CGRect) {
        swipe(in: frame, upwards: true)
    }

    private func swipe(in frame: CGRect, upwards: Bool) {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let startFraction = upwards ? 0.8 : 0.15
        let start = origin.withOffset(CGVector(dx: frame.midX - app.frame.minX,
                                               dy: frame.minY - app.frame.minY + frame.height * startFraction))
        let finish = start.withOffset(CGVector(dx: 0, dy: frame.height * (upwards ? -0.65 : 0.65)))
        start.press(forDuration: 0.01, thenDragTo: finish, withVelocity: .fast, thenHoldForDuration: 0)
    }

    func testServiceSetupConsentAndCallControls() {
        launch()
        XCTAssertEqual(item("calls.dial").label, "Set up calling")
        item("calls.dial").tap()
        XCTAssertEqual(item("calls.connection.status").label, "Calling service not connected")
        XCTAssertFalse(item("calls.connection.save").isEnabled)
        item("calls.serviceURL").tap(); item("calls.serviceURL").typeText("https://calling.invalid")
        item("calls.accessCode").tap(); item("calls.accessCode").typeText("test-only-access-code\n")
        reachable("calls.connection.save"); item("calls.connection.save").tap()
        XCTAssertEqual(item("calls.connection.status").label, "Calling service connected")
        item("calls.connection.done").tap()
        dismissNativePasswordPromptIfPresent()
        let settingsDismissed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            self.item("calls.dial").isHittable
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [settingsDismissed], timeout: 5), .completed)
        item("calls.dial").tap()
        XCTAssertTrue(app.alerts.staticTexts["Start a translated call?"].waitForExistence(timeout: 3))
        let consentBody = app.alerts.staticTexts.containing(
            NSPredicate(format: "label BEGINSWITH %@", "Call audio is sent to")
        ).firstMatch
        XCTAssertTrue(consentBody.exists)
        for disclosure in ["OpenAI", "Telnyx", "your configured calling service", "Charges may apply",
                           "Tell the other person", "AI translates the call", "a quiet original voice"] {
            XCTAssertTrue(consentBody.label.contains(disclosure), "Missing call disclosure: \(disclosure)")
        }
        XCTAssertFalse(consentBody.label.contains("Calls to this iPhone"))
        app.alerts.buttons["Cancel"].tap()
        XCTAssertFalse(item("calls.hangUp").exists)
        item("calls.dial").tap()
        XCTAssertTrue(app.alerts.buttons["Call"].waitForExistence(timeout: 3))
        app.alerts.buttons["Call"].tap()
        reachable("calls.mute"); reachable("calls.hangUp")
        XCTAssertEqual(item("calls.phase").label, "Call in progress")
        XCTAssertEqual(item("calls.elapsed").value as? String, "01:23")
        item("calls.mute").tap(); XCTAssertEqual(item("calls.mute").label, "Unmute")
        item("calls.hangUp").tap(); XCTAssertTrue(item("calls.dial").waitForExistence(timeout: 3))
        XCTAssertEqual(item("calls.phase").label, "Call ended")
    }

    private func dismissNativePasswordPromptIfPresent() {
        let nativePasswordChoice = app.buttons["Nie teraz"]
        guard nativePasswordChoice.waitForExistence(timeout: 3) else { return }
        let title = app.staticTexts["Zachować hasło?"]
        var previousFrame: CGRect?
        let promptReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard title.exists, nativePasswordChoice.isHittable else { previousFrame = nil; return false }
            let frame = nativePasswordChoice.frame
            defer { previousFrame = frame }
            return previousFrame == frame && UITestGeometry.contains(frame, in: self.app.frame)
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [promptReady], timeout: 5), .completed)
        nativePasswordChoice.tap()
        XCTAssertTrue(nativePasswordChoice.waitForNonExistence(timeout: 5), "Native Passwords prompt did not dismiss")
        XCTAssertFalse(title.exists)
    }

    func testCallContextCanBeSavedSelectedEditedAndRemoved() {
        launch(extra: ["--fixture-calls-configured"])
        reachable("calls.context")
        XCTAssertTrue(item("calls.context").label.contains("None"))
        item("calls.context").tap()
        XCTAssertTrue(item("calls.context.none").isSelected)
        item("calls.context.add").tap()
        let save = item("calls.context.save")
        XCTAssertFalse(save.isEnabled)
        item("calls.context.name").tap(); item("calls.context.name").typeText("Delivery")
        item("calls.context.notes").tap(); item("calls.context.notes").typeText("Atlas is a product name.")
        save.tap()
        let saved = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "calls.context.item.")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(saved.label.contains("Delivery"))
        let library = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        library.name = "Context library"; library.lifetime = .keepAlways; add(library)
        saved.tap()
        XCTAssertTrue(item("calls.context").waitForExistence(timeout: 5))
        XCTAssertTrue(item("calls.context").label.contains("Delivery"))
        item("calls.dial").tap()
        XCTAssertTrue(app.alerts.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "selected context")).firstMatch.exists)
        app.alerts.buttons["Cancel"].tap()
        item("calls.context").tap()
        XCTAssertTrue(saved.isSelected)
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "calls.context.edit.")).firstMatch.tap()
        item("calls.context.name").tap(); item("calls.context.name").typeText(" Atlas")
        save.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(saved.label.contains("Delivery Atlas"))
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "calls.context.edit.")).firstMatch.tap()
        reachable("calls.context.delete"); item("calls.context.delete").tap()
        app.alerts.buttons["Delete"].tap()
        XCTAssertTrue(item("calls.context.none").waitForExistence(timeout: 5))
        XCTAssertTrue(item("calls.context.none").isSelected)
        XCTAssertFalse(saved.exists)
        item("calls.context.done").tap()
        XCTAssertTrue(item("calls.context").label.contains("None"))
    }

    func testCallContextActionsInSixLanguagesAndBothOrientations() {
        let cases = [
            ("pl", "Kontekst", "Bez kontekstu", "Dodaj kontekst"),
            ("en", "Context", "No context", "Add context"),
            ("de", "Kontext", "Ohne Kontext", "Kontext hinzufügen"),
            ("fr", "Contexte", "Sans contexte", "Ajouter un contexte"),
            ("es", "Contexto", "Sin contexto", "Añadir contexto"),
            ("it", "Contesto", "Senza contesto", "Aggiungi contesto")
        ]
        for (language, title, none, add) in cases {
            XCUIDevice.shared.orientation = .portrait
            launch(language: language, extra: ["--fixture-calls-configured", "--fixture-small"]
                + (["pl", "fr", "it"].contains(language) ? ["--fixture-large", "--fixture-dark"] : []))
            for orientation: UIDeviceOrientation in [.portrait, .landscapeLeft] {
                XCUIDevice.shared.orientation = orientation
                reachable("calls.context")
                XCTAssertTrue(item("calls.context").label.contains(title))
                item("calls.context").tap()
                reachable("calls.context.add")
                XCTAssertEqual(item("calls.context.add").label, add)
                reachable("calls.context.none")
                XCTAssertEqual(item("calls.context.none").label, none)
                XCTAssertTrue(item("calls.context.none").isSelected)
                reachable("calls.context.done")
                item("calls.context.done").tap()
                XCTAssertTrue(item("calls.context.done").waitForNonExistence(timeout: 3))
            }
            app.terminate()
        }
    }

    func testDialerPastesInternationalPhoneNumber() {
        let formattedNumber = "+33 (6) 12-34-56-78"
        launch(language: "en", extra: ["--fixture-calls-configured", "--fixture-paste-phone", formattedNumber])
        let number = item("calls.number")
        number.tap()
        reachable("calls.number.paste")
        item("calls.number.paste").tap()
        waitForValue(number, "+33612345678")
        finishEditingPhone("calls.number")
        XCTAssertTrue(item("calls.dial").isEnabled)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testDialerDoesNotDialTextPastedWithoutAnInternationalPrefix() {
        let localNumber = "600 123 456"
        launch(extra: ["--fixture-calls-configured", "--fixture-paste-phone", localNumber])
        reachable("calls.number.paste")
        item("calls.number.paste").tap()
        waitForValue(item("calls.number"), localNumber)
        XCTAssertFalse(item("calls.dial").isEnabled)
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testLandscapeDialerKeepsPasteAndDoneReachableAboveKeyboard() {
        let formattedNumber = "00 33 (6) 12-34-56-78"
        launch(language: "pl", extra: ["--fixture-calls-configured", "--fixture-paste-phone", formattedNumber])
        XCUIDevice.shared.orientation = .landscapeLeft
        let number = item("calls.number")
        let paste = item("calls.number.paste")
        number.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 3))
        XCTAssertTrue(paste.isHittable)
        XCTAssertTrue(item("calls.number.keyboardDone").isHittable)
        paste.tap()
        waitForValue(number, "+33612345678")
        finishEditingPhone("calls.number")
        XCTAssertTrue(item("calls.dial").isHittable)
        XCTAssertTrue(item("calls.dial").isEnabled)
    }

    func testLocalContactCreateSearchSelectAndEdit() {
        let formattedNumber = "00 33\u{00A0}(6) 12–34–56–78"
        launch(extra: ["--fixture-calls-configured", "--fixture-paste-phone", formattedNumber])
        reachable("calls.source")
        item("calls.source").tap()
        reachable("choice.de")
        item("choice.de").tap()
        item("calls.target").tap()
        reachable("choice.fr")
        item("choice.fr").tap()

        reachable("calls.contacts")
        item("calls.contacts").tap()
        XCTAssertTrue(item("calls.contacts.empty").waitForExistence(timeout: 3))
        reachable("calls.contacts.add")
        XCTAssertEqual(item("calls.contacts.add").label, "New contact")
        item("calls.contacts.add").tap()
        let save = item("calls.contact.save")
        XCTAssertFalse(save.isEnabled)
        XCTAssertTrue(item("calls.contact.source").label.contains("Deutsch"))
        XCTAssertTrue(item("calls.contact.target").label.contains("Français"))
        item("calls.contact.source").tap()
        XCTAssertTrue(item("calls.contact.sourceList").waitForExistence(timeout: 3))
        let back = item("calls.contact.language.back")
        XCTAssertTrue(back.waitForExistence(timeout: 3))
        XCTAssertTrue(back.isHittable)
        assertMinimumHitHeight(back)
        back.tap()
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        XCTAssertTrue(item("calls.contact.source").label.contains("Deutsch"))
        item("calls.contact.target").tap()
        XCTAssertTrue(item("calls.contact.targetList").waitForExistence(timeout: 3))
        reachable("choice.it")
        item("choice.it").tap()
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        XCTAssertTrue(item("calls.contact.target").label.contains("Italiano"))
        item("calls.contact.firstName").tap(); item("calls.contact.firstName").typeText("Marie")
        item("calls.contact.lastName").tap(); item("calls.contact.lastName").typeText("Curie")
        item("calls.contact.company").tap(); item("calls.contact.company").typeText("Research Lab")
        reachable("calls.contact.phone.container")
        item("calls.contact.phone").tap()
        reachable("calls.contact.phone.paste")
        item("calls.contact.phone.paste").tap()
        waitForValue(item("calls.contact.phone"), "+33612345678")
        finishEditingPhone("calls.contact.phone")
        XCTAssertTrue(save.isEnabled)
        save.tap()

        let contact = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@ AND identifier BEGINSWITH %@ AND NOT (identifier BEGINSWITH %@)",
                                                       "Marie Curie", "calls.contact.", "calls.contact.edit.")).firstMatch
        XCTAssertTrue(contact.waitForExistence(timeout: 3))
        capture("Contacts in portrait")
        let search = item("calls.contacts.search")
        search.tap(); search.typeText("nomatch")
        XCTAssertEqual(item("calls.contacts.empty").label, "No matching contacts.")
        XCTAssertFalse(contact.exists)
        reachable("calls.contacts.clear")
        item("calls.contacts.clear").tap()
        XCTAssertTrue(contact.waitForExistence(timeout: 3))
        search.tap(); search.typeText("research")
        contact.tap()
        XCTAssertEqual(item("calls.contactName").label, "Marie Curie")
        XCTAssertEqual(item("calls.number").value as? String, "+33612345678")
        XCTAssertTrue(item("calls.source").label.contains("Deutsch"))
        XCTAssertTrue(item("calls.target").label.contains("Italiano"))

        item("calls.contacts").tap()
        let edit = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "calls.contact.edit.")).firstMatch
        XCTAssertTrue(edit.isHittable)
        assertMinimumHitHeight(edit)
        edit.tap()
        item("calls.contact.company").tap(); item("calls.contact.company").typeText(" Europe")
        save.tap()
        let updatedCompany = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "Research Lab Europe"), object: contact)
        XCTAssertEqual(XCTWaiter.wait(for: [updatedCompany], timeout: 3), .completed)
        item("calls.contacts.done").tap()
    }

    func testContactsRemainUsableInLandscapeWithLargeFrenchTextOnPolishSystem() {
        launch(language: "fr", extra: ["--fixture-calls-configured", "--fixture-large", "--fixture-dark"])
        XCUIDevice.shared.orientation = .landscapeLeft
        reachable("calls.contacts")
        XCTAssertTrue(item("calls.contacts").label.contains("Choisir un contact"))
        item("calls.contacts").tap()
        reachable("calls.contacts.add")
        XCTAssertEqual(item("calls.contacts.add").label, "Nouveau contact")
        capture("Empty contacts in French, large text")
        item("calls.contacts.add").tap()
        let cancel = item("calls.contact.cancel")
        let save = item("calls.contact.save")
        XCTAssertTrue(save.waitForExistence(timeout: 3))
        XCTAssertEqual(cancel.label, "Annuler")
        XCTAssertEqual(save.label, "Enregistrer")
        XCTAssertTrue(cancel.isHittable)
        XCTAssertFalse(save.isEnabled)
        for action in [cancel, save] {
            assertMinimumHitHeight(action)
            XCTAssertTrue(UITestGeometry.contains(action.frame, in: app.frame))
        }
        XCTAssertEqual(item("calls.contact.firstName").label, "Prénom")
        let form = app.collectionViews.firstMatch
        for _ in 0..<5 where !item("calls.contact.phone.container").exists { form.swipeUp() }
        reachable("calls.contact.phone.container")
        XCTAssertEqual(item("calls.contact.phone").label, "Numéro de téléphone")
        capture("New contact in French, large text")
    }

    private func waitForValue(_ field: XCUIElement, _ value: String, file: StaticString = #filePath, line: UInt = #line) {
        let valueChanged = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", value), object: field)
        XCTAssertEqual(XCTWaiter.wait(for: [valueChanged], timeout: 5), .completed, file: file, line: line)
    }

    private func finishEditingPhone(_ id: String, file: StaticString = #filePath, line: UInt = #line) {
        let done = item(id + ".keyboardDone")
        XCTAssertTrue(done.waitForExistence(timeout: 3), file: file, line: line)
        XCTAssertTrue(done.isHittable, file: file, line: line)
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 3), file: file, line: line)
        XCTAssertFalse(app.keyboards.firstMatch.exists, file: file, line: line)
    }

    private func capture(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    func testDistinctLanguageChoicesAndUnconfiguredErrorAreHonest() {
        launch(extra: ["--fixture-calls-error"])
        item("calls.source").tap(); item("choice.de").tap()
        item("calls.target").tap()
        XCTAssertFalse(item("choice.de").exists)
        for _ in 0..<3 { if item("choice.it").isHittable { break }; app.swipeUp() }
        item("choice.it").tap()
        XCTAssertTrue(item("calls.source").label.contains("Deutsch"))
        XCTAssertTrue(item("calls.target").label.contains("Italiano"))
        XCTAssertEqual(item("calls.dial").label, "Set up calling")
        item("phone.options").tap()
        item("calls.connection").tap()
        XCTAssertEqual(item("calls.connection.status").label, "Calling service not connected")
        XCTAssertEqual(item("calls.connection.error").label, "Could not connect. Check the service address and access code.")
    }
}
