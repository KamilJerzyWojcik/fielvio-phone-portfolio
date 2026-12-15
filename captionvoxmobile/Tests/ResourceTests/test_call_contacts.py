"""Foundation boundary: validated contacts survive a real atomic JSON round trip."""
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]

class CallContactTests(unittest.TestCase):
    def test_phone_validation_search_and_persistence(self):
        source = r'''
import Foundation

func require(_ value: @autoclosure () -> Bool, _ message: String) {
    if !value() { fatalError(message) }
}
let codes: Set<String> = ["en", "pl", "de", "fr", "es", "it"]
require(CallPhoneNumber.normalized(" +48 (600) 123-456 ") == "+48600123456", "formatted international number")
require(CallPhoneNumber.normalized("00 33\u{00A0}(6) 12–34–56–78") == "+33612345678", "explicit 00 prefix and Unicode separators")
require(CallPhoneNumber.normalized("+48\u{202F}600\u{00A0}123‑456") == "+48600123456", "formatted number copied from another app")
for invalid in ["600123456", "00048600123456", "+00123456789", "+12", "+1234567890123456", "+48call123456", "+٤٨٦٠٠١٢٣٤٥٦", "+48600123456;123"] {
    require(CallPhoneNumber.normalized(invalid) == nil, "invalid number admitted: \(invalid)")
}
let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("nested/contacts.json")
var store = try CallContactRepository(url: url, allowedLanguageCodes: codes)
let id = UUID()
let first = CallContact(id: id, firstName: "  Łukasz ", lastName: "Żółć", company: "Acme", phoneNumber: "+48 (600) 123-456", sourceLanguage: "pl", targetLanguage: "it")
try store.save(first)
let reopened = try CallContactRepository(url: url, allowedLanguageCodes: codes)
require(reopened.contacts.count == 1, "saved contact missing")
require(reopened.contacts[0].firstName == "Łukasz", "trimmed data")
require(reopened.contacts[0].phoneNumber == "+48600123456", "canonical phone")
require(reopened.contacts[0].matches("lukasz"), "diacritic insensitive search")
require(reopened.contacts[0].matches("ACME"), "company search")
require(reopened.contacts[0].matches("600 123"), "formatted phone search")
var changed = reopened.contacts[0]
changed.company = "New Company"; changed.targetLanguage = "de"
try store.save(changed)
let updated = try CallContactRepository(url: url, allowedLanguageCodes: codes)
require(updated.contacts.count == 1 && updated.contacts[0].id == id, "edit duplicated identity")
require(updated.contacts[0].company == "New Company" && updated.contacts[0].targetLanguage == "de", "edit not persisted")
for pair in [("en", "en"), ("auto", "pl"), ("sv", "de")] {
    var invalid = changed; invalid.sourceLanguage = pair.0; invalid.targetLanguage = pair.1
    do { try store.save(invalid); fatalError("invalid languages persisted") } catch CallContactError.invalidLanguages {}
}
let afterRejected = try CallContactRepository(url: url, allowedLanguageCodes: codes)
require(afterRejected.contacts == updated.contacts, "rejected write altered data")
let original = try Data(contentsOf: url)
try Data("not-json".utf8).write(to: url, options: .atomic)
do { _ = try CallContactRepository(url: url, allowedLanguageCodes: codes); fatalError("corrupt data silently reset") } catch {}
let afterCorrupt = try Data(contentsOf: url)
require(afterCorrupt == Data("not-json".utf8), "corrupt data overwritten")
try original.write(to: url, options: .atomic)
let blocker = url.deletingLastPathComponent().appendingPathComponent("file")
try Data().write(to: blocker)
var unwritable = try CallContactRepository(url: blocker.appendingPathComponent("contacts.json"), allowedLanguageCodes: codes)
do { try unwritable.save(changed); fatalError("failed disk write accepted") } catch {}
require(unwritable.contacts.isEmpty, "failed disk write changed visible data")
let pairURL = url.deletingLastPathComponent().appendingPathComponent("pairs.json")
var pairs = try CallContactRepository(url: pairURL, allowedLanguageCodes: codes)
for source in codes {
    for target in codes where source != target {
        try pairs.save(CallContact(firstName: source, lastName: target, phoneNumber: "+12025550123", sourceLanguage: source, targetLanguage: target))
    }
}
let readPairs = try CallContactRepository(url: pairURL, allowedLanguageCodes: codes)
require(readPairs.contacts.count == 30, "not all distinct language pairs survived")
print("PASS contacts validation and atomic persistence")
'''
        with tempfile.TemporaryDirectory(prefix="cvx-contacts-") as directory:
            temp = Path(directory)
            main = temp / "main.swift"
            main.write_text(source)
            inputs = sorted((ROOT / "Sources/Core").glob("CallContact*.swift"))
            inputs.append(ROOT / "Sources/Core/CallPhoneNumber.swift")
            result = subprocess.run(["xcrun", "swiftc", "-module-cache-path", str(temp / "module-cache"), *map(str, inputs), str(main), "-o", str(temp / "test")], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            result = subprocess.run([str(temp / "test"), str(temp)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("PASS contacts", result.stdout)

if __name__ == "__main__":
    unittest.main()
