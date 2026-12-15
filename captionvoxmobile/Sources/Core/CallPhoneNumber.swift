import Foundation

/// Dialing accepts an explicit international number, never an inferred country.
enum CallPhoneNumber {
    private static let separators = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "().-\u{2010}\u{2011}\u{2012}\u{2013}\u{2014}\u{2212}\u{200e}\u{200f}")
    )

    static func normalized(_ input: String) -> String? {
        let value = String(String.UnicodeScalarView(input.unicodeScalars.filter { !separators.contains($0) }))
        let digits: Substring
        if value.hasPrefix("+") { digits = value.dropFirst() }
        else if value.hasPrefix("00") { digits = value.dropFirst(2) }
        else { return nil }
        guard (8...15).contains(digits.count), digits.first != "0",
              digits.unicodeScalars.allSatisfy({ (48...57).contains($0.value) }) else { return nil }
        return "+" + digits
    }
}
