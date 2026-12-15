import Foundation

struct RuntimeFailure: Error, LocalizedError {
    let code: String
    var errorDescription: String? { code }
}
