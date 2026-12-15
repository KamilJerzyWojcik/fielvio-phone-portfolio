import XCTest
@testable import FielvioPhone

@MainActor
final class CallContextStoreTests: XCTestCase {
    func testLocalLibraryRoundTripEditAndDelete() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("call-contexts.json")
        let store = CallContextStore(url: url)
        let invoice = CallContext(name: "Invoice", notes: "Use the name Mühl & Fils.")
        var delivery = CallContext(name: "  Delivery ", notes: "  Orders use the Atlas code.\n")
        XCTAssertTrue(store.save(invoice))
        XCTAssertTrue(store.save(delivery))
        XCTAssertEqual(store.contexts.map(\.name), ["Delivery", "Invoice"])
        XCTAssertEqual(store.context(with: delivery.id)?.notes, "Orders use the Atlas code.")
        delivery.notes = "Atlas was renamed to Orion."
        XCTAssertTrue(store.save(delivery))
        let restored = CallContextStore(url: url)
        XCTAssertEqual(restored.contexts, [try XCTUnwrap(delivery.validated()), invoice])
        XCTAssertTrue(restored.delete(delivery.id))
        XCTAssertEqual(CallContextStore(url: url).contexts, [invoice])
    }

    func testInvalidChangesAndUnreadableFileAreNeverOverwritten() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let store = CallContextStore(url: url)
        var context = CallContext(name: "Terms", notes: "Atlas is a proper name.")
        XCTAssertTrue(store.save(context))
        let saved = try Data(contentsOf: url)
        context.notes = String(repeating: "é", count: CallContext.notesLimit + 1)
        XCTAssertFalse(store.save(context))
        XCTAssertEqual(try Data(contentsOf: url), saved)

        let corrupt = Data("not a document".utf8)
        try corrupt.write(to: url)
        let unreadable = CallContextStore(url: url)
        XCTAssertEqual(unreadable.errorKey, .callsContextLoadFailed)
        XCTAssertFalse(unreadable.save(CallContext(name: "New", notes: "A valid note.")))
        XCTAssertFalse(unreadable.delete(context.id))
        XCTAssertEqual(try Data(contentsOf: url), corrupt)
    }
}
