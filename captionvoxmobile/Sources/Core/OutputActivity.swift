import Foundation

struct NativeOutputActivitySnapshot: Decodable {
    let lastVoiceNanoseconds: Int64?
    let monotonicNanoseconds: Int64?
    let outputMuted: Bool?
    enum CodingKeys: String, CodingKey {
        case lastVoiceNanoseconds = "last_voice_ns"
        case monotonicNanoseconds = "monotonic_ns"
        case outputMuted = "output_muted"
    }
}

/// Observes rendered voice, not provider text or queued speech.
struct OutputActivity {
    static let holdMilliseconds = 400
    private(set) var active = false
    mutating func observe(_ snapshot: NativeOutputActivitySnapshot?, stopped: Bool) -> Bool? {
        let speaking: Bool
        if !stopped, snapshot?.outputMuted == false,
           let voice = snapshot?.lastVoiceNanoseconds, voice > 0,
           let now = snapshot?.monotonicNanoseconds, now >= voice {
            speaking = now - voice <= Int64(Self.holdMilliseconds) * 1_000_000
        } else {
            speaking = false
        }
        guard speaking != active else { return nil }
        active = speaking
        return speaking
    }
}
