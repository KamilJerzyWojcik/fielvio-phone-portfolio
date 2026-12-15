import Foundation

/// One clock drives both mixes. WebRTC supplies samples whenever available.
enum CallAudioClock {
    typealias Schedule = @MainActor (@escaping @Sendable () -> Void) -> (() -> Void)
    static let samplesPerTick = 240 // 10 ms at 24 kHz

    static func schedule(_ tick: @escaping @Sendable () -> Void) -> () -> Void {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "pl.fielvio.phone.call-mix", qos: .userInitiated))
        timer.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
        timer.setEventHandler(handler: tick)
        timer.resume()
        return { timer.cancel() }
    }
}

/// The same synchronous fence covers input, mixer ticks and output handoff.
/// Stop closes it before cleanup suspends on the audio engine or the network.
final class CallAudioAdmission: @unchecked Sendable {
    enum Direction: CaseIterable { case outgoing, incoming }
    struct TranslationSink {
        let id: UUID
        let submit: @Sendable ([Float]) -> Bool
        let rejected: @Sendable () -> Void
    }

    private let lock = NSLock()
    private var connected = false
    private var muted = false
    private var stopped = false
    private var volume: CallVolume
    private var outgoing = CallAudioMix()
    private var incoming = CallAudioMix()
    private var wasConnected = false
    private var microphoneMuteCount = 0

    init(volume: CallVolume = .standard) { self.volume = volume }

    var diagnostics: CallAudioDiagnostics {
        lock.withLock {
            CallAudioDiagnostics(outgoing: outgoing.statistics, incoming: incoming.statistics,
                                 wasConnected: wasConnected, microphoneMuteCount: microphoneMuteCount, volume: volume)
        }
    }

    func setVolume(_ value: CallVolume) {
        lock.withLock {
            guard !stopped else { return }
            volume = value
            outgoing.applyVolume(value); incoming.applyVolume(value)
        }
    }

    func setConnected(_ value: Bool) {
        lock.withLock {
            guard !stopped else { return }
            connected = value
            wasConnected = wasConnected || value
            if !value { outgoing.clear(); incoming.clear() }
        }
    }

    func setMuted(_ value: Bool) {
        lock.withLock {
            guard !stopped, muted != value else { return }
            muted = value
            if value { microphoneMuteCount += 1; outgoing.clear() }
        }
    }

    func stop() {
        lock.withLock {
            stopped = true; connected = false
            outgoing.clear(); incoming.clear()
            outgoing.translationSink = nil; incoming.translationSink = nil
        }
    }

    func setTranslation(_ sink: TranslationSink?, for direction: Direction) {
        lock.withLock {
            guard !stopped else { return }
            switch direction {
            case .outgoing: outgoing.setTranslation(sink)
            case .incoming: incoming.setTranslation(sink)
            }
        }
    }

    private func withLane(_ direction: Direction, _ action: (inout CallAudioMix) -> Bool) -> Bool {
        lock.withLock {
            guard connected, !stopped, !(muted && direction == .outgoing) else { return true }
            switch direction {
            case .outgoing: return action(&outgoing)
            case .incoming: return action(&incoming)
            }
        }
    }

    func acceptInput(_ direction: Direction, samples: () -> [Float]?, submit: (([Float]) -> Bool)? = nil) -> Bool {
        var rejected: (() -> Void)?
        let accepted = withLane(direction) { lane in
            guard let samples = samples() else { return false }
            lane.statistics.input.observe(samples)
            if volume.original > 0 { lane.bufferOriginal(samples) }
            guard let submit = submit ?? lane.translationSink?.submit else { return true }
            if submit(samples) {
                lane.statistics.submittedModelBuffers += 1
            } else {
                lane.statistics.rejectedModelBuffers += 1
                rejected = lane.translationSink?.rejected
                lane.setTranslation(nil)
            }
            return true
        }
        rejected?()
        return accepted
    }

    func acceptTranslation(_ direction: Direction, pcm: Data, id: UUID? = nil) -> Bool {
        withLane(direction) { lane in
            if let id, lane.translationSink?.id != id { return true }
            guard let samples = CallPCM.samples(pcm, maximumSamples: CallPCMQueue.capacity) else {
                lane.statistics.invalidDecoderBuffers += 1
                lane.setTranslation(nil)
                return false
            }
            lane.statistics.decoder.observe(samples)
            if volume.lector > 0 { lane.bufferTranslation(samples) }
            return true
        }
    }

    func deliverOutput(_ direction: Direction, deliver: (Data) -> Bool) -> Bool {
        withLane(direction) { lane in
            guard let pcm = lane.render(volume: volume) else { return true }
            guard deliver(pcm) else { lane.statistics.rejectedOutputBuffers += 1; return false }
            lane.statistics.deliveredOutputBuffers += 1
            return true
        }
    }
}

/// 200 ms per track. The mix keeps fresh PCM on overrun and pads short frames
/// with silence. Buffers exist only in memory and are cleared at mute/stop.
private struct CallAudioMix {
    private var original = CallPCMQueue()
    private var translation = CallPCMQueue()
    private var primed = false
    private static let primingSamples = 1_440 // 60 ms of input callback jitter
    private static let samplesPerMillisecond = 24
    private static let duckedGain: Float = 0.25
    private static let attackSamples = Float(10 * samplesPerMillisecond)
    private static let releaseSamples = Float(80 * samplesPerMillisecond)
    private var voiceHoldSamples = 0
    private var priorityGain: Float = 1
    var translationSink: CallAudioAdmission.TranslationSink?
    var statistics = CallAudioLaneStatistics()

    mutating func setTranslation(_ sink: CallAudioAdmission.TranslationSink?) {
        translationSink = sink
        translation.clear()
        restoreOriginalLevel()
    }

    mutating func applyVolume(_ volume: CallVolume) {
        if volume.original == 0 { original.clear(); primed = false }
        if volume.lector == 0 { translation.clear(); restoreOriginalLevel() }
    }

    private mutating func restoreOriginalLevel() { voiceHoldSamples = 0; priorityGain = 1 }

    mutating func clear() {
        original.clear(); translation.clear(); primed = false
        restoreOriginalLevel()
    }

    mutating func bufferOriginal(_ input: [Float]) {
        statistics.droppedOriginalSamples += original.append(input)
    }

    mutating func bufferTranslation(_ input: [Float]) {
        statistics.droppedTranslationSamples += translation.append(input)
    }

    mutating func render(volume: CallVolume) -> Data? {
        let frameSamples = CallAudioClock.samplesPerTick
        let voice = translation.take(frameSamples)
        let speech = (primed || original.count >= Self.primingSamples) ? original.take(frameSamples) : []
        primed = !speech.isEmpty && original.count > 0
        let lectorGain = Float(volume.lector), originalGain = Float(volume.original)
        let startGain = priorityGain
        advancePriority(voice, frameSamples: frameSamples, lectorGain: lectorGain)
        guard !voice.isEmpty || !speech.isEmpty else { return nil }
        let endGain = priorityGain
        var mixed = [Float](repeating: 0, count: frameSamples)
        for i in mixed.indices {
            let narrator = i < voice.count ? lectorGain * voice[i] : 0
            let priority = startGain + (endGain - startGain) * (Float(i + 1) / Float(frameSamples))
            mixed[i] = narrator + (i < speech.count ? originalGain * priority * speech[i] : 0)
        }
        // Limit only genuinely overloaded frames, keeping both tracks in proportion.
        let peak = mixed.reduce(Float(Int16.max) / 32_768) { max($0, abs($1)) }
        let headroom = Float(Int16.max) / (32_768 * peak)
        let output = mixed.map { $0 * headroom }
        statistics.mix.observe(output)
        return CallPCM.encode(output)
    }

    private mutating func advancePriority(_ voice: [Float], frameSamples: Int, lectorGain: Float) {
        let speaking = voice.contains { abs($0) * lectorGain >= CallSignalStatistics.activityThreshold }
        if speaking { voiceHoldSamples = OutputActivity.holdMilliseconds * Self.samplesPerMillisecond }
        let ducking = voiceHoldSamples > 0
        if !speaking { voiceHoldSamples = max(0, voiceHoldSamples - frameSamples) }
        let range = 1 - Self.duckedGain
        if ducking {
            priorityGain = max(Self.duckedGain, priorityGain - range * Float(frameSamples) / Self.attackSamples)
        } else {
            priorityGain = min(1, priorityGain + range * Float(frameSamples) / Self.releaseSamples)
        }
    }
}

private struct CallPCMQueue {
    static let capacity = 4_800
    private var ring = [Float](repeating: 0, count: capacity)
    private var read = 0
    private(set) var count = 0

    mutating func append(_ values: [Float]) -> Int {
        let input = values.suffix(Self.capacity)
        let dropped = max(0, count + input.count - Self.capacity)
        read = (read + dropped) % Self.capacity
        count -= dropped
        for (offset, sample) in input.enumerated() {
            ring[(read + count + offset) % Self.capacity] = sample.isFinite ? min(1, max(-1, sample)) : 0
        }
        count += input.count
        return dropped + values.count - input.count
    }

    mutating func take(_ maximum: Int) -> [Float] {
        let size = min(count, maximum)
        let output = (0..<size).map { ring[(read + $0) % Self.capacity] }
        read = (read + size) % Self.capacity
        count -= size
        return output
    }

    mutating func clear() { read = 0; count = 0 }
}

enum CallPCM {
    static func encode(_ samples: [Float]) -> Data {
        var pcm = Data(count: samples.count * 2)
        pcm.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for (index, sample) in samples.enumerated() {
                let value = Int16(clamping: Int((sample * 32_768).rounded()))
                bytes.storeBytes(of: value.littleEndian, toByteOffset: index * 2, as: Int16.self)
            }
        }
        return pcm
    }

    static func samples(_ pcm16LE24k: Data, maximumSamples: Int = 24_000) -> [Float]? {
        guard !pcm16LE24k.isEmpty, pcm16LE24k.count % 2 == 0,
              pcm16LE24k.count / 2 <= maximumSamples else { return nil }
        return pcm16LE24k.withUnsafeBytes { raw in
            (0..<(raw.count / 2)).map {
                Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32768
            }
        }
    }
}

/// Bounded speech playback and an exclusive local ringback source. Ringback
/// never enters the conversation FIFO or the two model directions.
final class CallPCMPlaybackBuffer: @unchecked Sendable {
    private static let ringTone: [Float] = (0..<24_000).map { sample in
        let edge = min(sample, 23_999 - sample)
        let envelope = min(1, Float(edge) / 240)
        return Float(sin(2 * .pi * 425 * Double(sample) / 24_000)) * (0.063 * envelope)
    }
    private static let cadenceSamples = 120_000
    private let lock = NSLock()
    private let capacity: Int
    private var samples: [Float]
    private let ringTone = CallPCMPlaybackBuffer.ringTone
    private var read = 0, used = 0
    private var ringCursor: Int?
    private var conversationEnabled = true
    private var stopped = false
    init(capacity: Int = 24_000) {
        self.capacity = max(1, capacity)
        samples = Array(repeating: 0, count: self.capacity)
    }
    func append(_ pcm: Data) -> Bool {
        guard let values = CallPCM.samples(pcm, maximumSamples: capacity) else { return false }
        return lock.withLock {
            guard !stopped else { return false }
            guard conversationEnabled, ringCursor == nil else { return true }
            guard values.count <= samples.count - used else { return false }
            for (offset, sample) in values.enumerated() { samples[(read + used + offset) % samples.count] = sample }
            used += values.count
            return true
        }
    }
    func render(into destination: UnsafeMutablePointer<Float>, count: Int) {
        lock.withLock {
            if var cursor = ringCursor {
                for index in 0..<count {
                    destination[index] = cursor < ringTone.count ? ringTone[cursor] : 0
                    cursor += 1
                    if cursor == Self.cadenceSamples { cursor = 0 }
                }
                ringCursor = cursor
                return
            }
            for index in 0..<count {
                if !stopped && conversationEnabled && used > 0 {
                    destination[index] = samples[read]; read = (read + 1) % samples.count; used -= 1
                } else { destination[index] = 0 }
            }
        }
    }
    func setRinging(_ value: Bool) {
        lock.withLock {
            guard !stopped else { return }
            if value {
                if ringCursor == nil { ringCursor = 0; used = 0 }
            } else { ringCursor = nil }
        }
    }
    func setConversationEnabled(_ value: Bool) {
        lock.withLock {
            guard !stopped else { return }
            conversationEnabled = value
            if !value { used = 0 }
        }
    }
    func stop() { lock.withLock { stopped = true; used = 0; ringCursor = nil } }
}
