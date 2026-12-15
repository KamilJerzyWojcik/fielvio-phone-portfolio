import XCTest
@testable import FielvioPhone

final class MobileLanguageResourceTests: XCTestCase {
    func testBundledPromptsCoverExactlyThirtyCallDirections() throws {
        let registry = try MobileResources.read("languages", as: LanguageRegistry.self)
        let catalog = try MobileResources.read("prompts", as: PromptCatalog.self)
        let codes = Set(registry.languages.map(\.code))
        XCTAssertEqual(codes, ["en", "pl", "de", "fr", "es", "it"])
        XCTAssertEqual(catalog.specs.count, 60)
        XCTAssertTrue(catalog.specs.allSatisfy { $0.mode == "lector" })
        for source in codes {
            for target in codes {
                if source == target { XCTAssertThrowsError(try catalog.spec(source: source, target: target)); continue }
                let spec = try catalog.spec(source: source, target: target)
                XCTAssertEqual(spec.sourceLanguage, source)
                XCTAssertEqual(spec.targetLanguage, target)
                XCTAssertFalse(spec.prompt.isEmpty)
            }
        }
        for outside in ["pt", "nl", "cs", "uk", "ro", "auto"] {
            XCTAssertThrowsError(try catalog.spec(source: outside, target: "en"))
            XCTAssertThrowsError(try catalog.spec(source: "en", target: outside))
        }
    }

    func testBundleUsesOnlyTheSixCallLocalizationsAndAMicrophonePurposeString() throws {
        let expected: Set<String> = ["en", "pl", "de", "fr", "es", "it"]
        XCTAssertEqual(Set(Bundle.main.localizations).subtracting(["Base"]), expected)
        for code in expected {
            let path = try XCTUnwrap(Bundle.main.path(forResource: code, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            let purpose = "NSMicrophoneUsageDescription"
            let description = bundle.localizedString(forKey: purpose, value: nil, table: "InfoPlist")
            XCTAssertNotEqual(description, purpose, code)
            XCTAssertFalse(description.isEmpty, code)
        }
    }
}
