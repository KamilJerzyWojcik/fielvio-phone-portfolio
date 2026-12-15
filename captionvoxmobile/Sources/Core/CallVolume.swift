import Foundation

/// Playback gains shared by both listeners. Values are linear, from zero to one.
struct CallVolume: Equatable, Sendable {
    static let standard = Self()
    let lector: Double
    let original: Double

    init(lector: Double? = nil, original: Double? = nil) {
        self.lector = Self.clamped(lector, defaultValue: 0.85)
        self.original = Self.clamped(original, defaultValue: 0.10)
    }

    private static func clamped(_ value: Double?, defaultValue: Double) -> Double {
        guard let value, value.isFinite else { return defaultValue }
        return min(1, max(0, value))
    }
}
