import XCTest
@testable import FielvioPhone

@MainActor
final class CallContactStoreTests: XCTestCase {
    private let codes: Set<String> = ["en", "pl", "de", "fr", "es", "it"]

    func testCreateAndEditRoundTripPreservesIdentityAndAllFields() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("contacts.json")
        let store = CallContactStore(allowedLanguageCodes: codes, url: url)
        var contact = CallContact(firstName: "Ana", lastName: "Martín", company: "Studio", phoneNumber: "+34 600 123 456", sourceLanguage: "es", targetLanguage: "fr")
        XCTAssertTrue(store.save(contact))
        contact.company = "New Studio"; contact.sourceLanguage = "it"
        XCTAssertTrue(store.save(contact))
        let restored = CallContactStore(allowedLanguageCodes: codes, url: url)
        XCTAssertEqual(restored.contacts, [try contact.validated(allowedLanguageCodes: codes)])
        XCTAssertNil(restored.errorKey)
    }

    func testCorruptContactsSurfaceReadErrorAndCannotBeOverwritten() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let original = Data("corrupt".utf8)
        try original.write(to: url)
        let store = CallContactStore(allowedLanguageCodes: codes, url: url)
        XCTAssertEqual(store.errorKey, .callsContactsLoadFailed)
        XCTAssertFalse(store.save(CallContact(phoneNumber: "+48600123456")))
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testInvalidEditDoesNotChangePersistedContact() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = CallContactStore(allowedLanguageCodes: codes, url: url)
        var contact = CallContact(firstName: "Marie", phoneNumber: "+33612345678", sourceLanguage: "fr", targetLanguage: "de")
        XCTAssertTrue(store.save(contact))
        let before = try Data(contentsOf: url)
        contact.targetLanguage = "fr"
        XCTAssertFalse(store.save(contact))
        XCTAssertEqual(store.errorKey, .callsInvalidLanguages)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }
}
