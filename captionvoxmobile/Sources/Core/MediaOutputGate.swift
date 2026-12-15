import Foundation

/// A volume request belongs to one native peer. Stop cannot be undone by gain.
struct MediaOutputGate {
    struct Request {
        fileprivate let generation: UInt64
        let value: Double
    }
    private var generation: UInt64 = 0
    private(set) var isStopped = true
    mutating func begin() { generation &+= 1; isStopped = false }
    mutating func stop() { isStopped = true }
    func request(_ value: Double) -> Request? {
        guard !isStopped, value.isFinite else { return nil }
        return Request(generation: generation, value: min(1, max(0, value)))
    }
    func accepts(_ request: Request) -> Bool {
        !isStopped && request.generation == generation
    }
}
