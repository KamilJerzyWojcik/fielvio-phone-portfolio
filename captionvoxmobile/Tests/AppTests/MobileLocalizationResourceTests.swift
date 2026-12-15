import Foundation
import XCTest
@testable import FielvioPhone

final class MobileLocalizationResourceTests: XCTestCase {
    func testBuiltBundleIncludesPrivacyReasonsAndStandaloneProductIdentity() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "PrivacyInfo", withExtension: "xcprivacy"))
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any])
        XCTAssertEqual(manifest["NSPrivacyTracking"] as? Bool, false)
        let apis = try XCTUnwrap(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let names = Set(apis.compactMap { $0["NSPrivacyAccessedAPIType"] as? String })
        XCTAssertTrue(names.contains("NSPrivacyAccessedAPICategoryUserDefaults"))
        XCTAssertTrue(names.contains("NSPrivacyAccessedAPICategorySystemBootTime"))
        XCTAssertTrue(names.contains("NSPrivacyAccessedAPICategoryFileTimestamp"))
        for api in apis { XCTAssertFalse((api["NSPrivacyAccessedAPITypeReasons"] as? [String] ?? []).isEmpty) }
        XCTAssertEqual(Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String, "FielvioPhone")
        XCTAssertEqual(Bundle.main.bundleIdentifier, "pl.fielvio.phone")
        XCTAssertNil(Bundle.main.infoDictionary?["NSScreenCaptureUsageDescription"])
        XCTAssertEqual(Bundle.main.infoDictionary?["UIBackgroundModes"] as? [String], ["audio"])
        let urls = try XCTUnwrap(Bundle.main.infoDictionary?["CFBundleURLTypes"] as? [[String: Any]])
        XCTAssertEqual(urls.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }, ["fielvio-phone-telnyx"])
    }
    func testBaseInfoPlistContainsTheGeneratedMicrophoneDescription() throws {
        // Read the base plist directly: object(forInfoDictionaryKey:) can mask
        // a missing required key by consulting localized InfoPlist.strings.
        let description = try XCTUnwrap(Bundle.main.infoDictionary?["NSMicrophoneUsageDescription"] as? String)
        XCTAssertEqual(description, MobileLocalization.text(.callsMicrophoneExplanation, locale: Locale(identifier: "en")))
        XCTAssertFalse(description.contains("$("), "Build-setting placeholders must be expanded in the installed bundle")
    }

    func testEveryTypedKeyResolvesFromEveryRealBundledLanguage() {
        XCTAssertEqual(MobileStringKey.supportedLanguageCodes, ["en", "pl", "de", "fr", "es", "it"])
        for language in MobileStringKey.supportedLanguageCodes {
            for key in MobileStringKey.allCases {
                let result = MobileLocalization.text(key, locale: Locale(identifier: language))
                XCTAssertNotEqual(result, key.rawValue, "\(language)/\(key.rawValue)")
                XCTAssertFalse(result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(language)/\(key.rawValue)")
            }
        }
    }

    func testExplicitLocaleChangesRealBundleCopyWithinOneProcess() {
        let expected = ["en": "Call", "pl": "Zadzwoń", "de": "Anrufen", "fr": "Appeler", "es": "Llamar", "it": "Chiama"]
        for language in ["en", "pl", "de", "fr", "es", "it", "pl", "en"] {
            XCTAssertEqual(MobileLocalization.text(.callsDial, locale: Locale(identifier: language)), expected[language])
        }
        XCTAssertEqual(MobileLocalization.text(.callsDial, locale: Locale(identifier: "es_MX")), expected["es"])
        XCTAssertEqual(MobileLocalization.clock(65), "01:05")
    }
}
